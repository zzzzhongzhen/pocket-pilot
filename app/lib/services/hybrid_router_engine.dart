import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../models/chat_event.dart';
import '../models/local_model_info.dart';
import '../models/routing_audit.dart';
import '../storage/local_memory_store.dart';
import '../storage/local_notes_store.dart';
import 'chat_engine.dart';
import 'hybrid_router.dart';
import 'local_llm_bridge.dart';
import 'offline_hybrid_rag.dart';
import 'semantic_router.dart';

/// M3/M5a · 端云智能协同代理引擎：实现同一套 [ChatEngine] 接口，对上层完全透明。
/// 支持 `forceLocal: true` 让「仅本地隐私模式」也完整享有本地离线混合 RAG 与多轮上下文，且绝不触发云端。
class HybridRouterEngine implements ResumableChatEngine, ContextualChatEngine {
  HybridRouterEngine({
    required this.router,
    required this.ragService,
    required this.cloudEngine,
    required this.localEngine,
    required this.notesRepository,
    required this.memoryRepository,
    required this.localModelReadyResolver,
    this.isOfflineResolver,
    this.bridge,
    this.embeddingModelResolver,
    this.forceLocal = false,
    SemanticRouter? semanticRouter,
  }) : _semanticRouter = semanticRouter ?? SemanticRouter();

  final HybridRouter router;
  final OfflineHybridRagService ragService;
  final ChatEngine cloudEngine;
  final ChatEngine localEngine;
  final LocalNotesRepository notesRepository;
  final LocalMemoryRepository memoryRepository;
  final bool Function() localModelReadyResolver;
  final bool Function()? isOfflineResolver;
  final LocalLlmBridge? bridge;
  final LocalModelRecord? Function()? embeddingModelResolver;
  final bool forceLocal;
  final SemanticRouter _semanticRouter;

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    return sendMessageWithHistory(
      userId: userId,
      threadId: threadId,
      message: message,
      memoryContext: memoryContext,
    );
  }

  @override
  ChatStreamHandle sendMessageWithHistory({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
    List<ChatHistoryTurn> history = const [],
  }) {
    final decision = forceLocal
        ? const RouteDecision(
            target: RouteTarget.local,
            reason: '仅本地隐私模式 · 启用离线 RAG（数据不出端）',
            confidence: 1.0,
            privacyLocked: true,
            latencyUs: 0,
            ruleLayer: 'force-local',
          )
        : router.route(
            message,
            isOffline: isOfflineResolver?.call() ?? false,
            localModelReady: localModelReadyResolver(),
          );
    final useLocal = decision.target == RouteTarget.local;

    final controller = StreamController<SseEvent>();
    final recalledCompleter = Completer<List<String>>();
    final auditCompleter = Completer<RoutingAuditRecord>();
    Completer<void>? activeCompleter;
    StreamSubscription<SseEvent>? sub;
    ChatStreamHandle? innerHandle;
    var isCancelled = false;

    void completeRecalled(List<String> items) {
      if (!recalledCompleter.isCompleted) {
        recalledCompleter.complete(items);
      }
    }

    void completeAudit(RoutingAuditRecord record) {
      if (!auditCompleter.isCompleted) {
        auditCompleter.complete(record);
      }
    }

    Future<void> cancel() async {
      if (isCancelled) return;
      isCancelled = true;
      completeRecalled(const []);
      completeAudit(
        RoutingAuditRecord(
          target: decision.target,
          ruleLayer: decision.ruleLayer,
          reason: decision.reason,
          latencyUs: decision.latencyUs,
          complexityScore: decision.complexityScore,
          privacyLocked: decision.privacyLocked,
        ),
      );
      await sub?.cancel();
      sub = null;
      await innerHandle?.cancel();
      innerHandle = null;
      // 显式完成 completer，防止 run() 协程永久悬空泄漏
      if (activeCompleter != null && !activeCompleter!.isCompleted) {
        activeCompleter!.complete();
      }
      if (!controller.isClosed) {
        await controller.close();
      }
    }

    Future<void> run() async {
      final recalledSet = LinkedHashSet<String>.from(memoryContext);
      var effectiveDecision = decision;
      var effectiveUseLocal = useLocal;
      var blockedNotesCount = 0;
      var blockedPrivateMemCount = 0;
      var ragBackend = '本地词法哈希';
      try {
        String? neuralModelId;
        Future<Float32List?> Function(String text)? neuralEmbedder;
        final embRecord = embeddingModelResolver?.call();
        if (bridge != null &&
            embRecord != null &&
            embRecord.status == ModelDownloadStatus.ready &&
            embRecord.localPath != null) {
          try {
            await bridge!.loadEmbeddingModel(
              modelPath: embRecord.localPath!,
              nCtx: embRecord.spec.nCtx,
            );
            neuralModelId = embRecord.spec.id;
            neuralEmbedder = bridge!.embedText;
            ragBackend = 'bge-small-zh-v1.5 神经向量';
          } catch (_) {
            // 原生 Embedding 未就绪时静默降级为 N-gram 特征哈希向量
            neuralModelId = null;
            neuralEmbedder = null;
          }
        }

        // M9e · L2 BGE 语义路由二次判定（仅对未命中 L1 的 L2-simple 生效，不突破任何隐私/离线闸门）
        if (!forceLocal &&
            effectiveDecision.ruleLayer == 'L2-simple' &&
            !(isOfflineResolver?.call() ?? false) &&
            neuralEmbedder != null &&
            neuralModelId != null) {
          final sem = await _semanticRouter.classify(
            query: message,
            modelId: neuralModelId,
            embedder: neuralEmbedder,
          );
          if (sem != null && sem.target == RouteTarget.cloud) {
            effectiveDecision = RouteDecision(
              target: RouteTarget.cloud,
              reason: '端侧 BGE 语义路由识别为复杂规划/决策意图，协同云端推理',
              confidence: (0.70 + sem.margin.clamp(0.0, 0.25)).clamp(0.0, 0.96),
              latencyUs: effectiveDecision.latencyUs + sem.latencyUs,
              privacyLocked: false,
              requiresRedaction: false,
              complexityScore: sem.cloudSimilarity.clamp(0.0, 1.0),
              ruleLayer: 'L2-semantic-bge',
            );
            effectiveUseLocal = false;
          }
        }

        final allMemories = await memoryRepository.listMemories(
          includePrivate: true,
        );
        final allNotes = await notesRepository.listNotes();
        if (!effectiveUseLocal) {
          blockedNotesCount = allNotes.length;
          blockedPrivateMemCount = allMemories.where((m) => m.isPrivate).length;
        }
        final memories = effectiveUseLocal
            ? allMemories
            : allMemories.where((m) => !m.isPrivate).toList(growable: false);
        final corpus = <RagDocument>[
          for (final m in memories) RagDocument.fromMemory(m),
        ];
        if (effectiveUseLocal) {
          for (final n in allNotes) {
            corpus.add(RagDocument.fromNote(n));
          }
        }

        final hits = await ragService.searchAsync(
          query: message,
          corpus: corpus,
          topK: 3,
          includePrivate: effectiveUseLocal,
          neuralModelId: neuralModelId,
          neuralEmbedder: neuralEmbedder,
          onCacheBackfill: neuralModelId == null
              ? null
              : (doc, vec) async {
                  final recordId = doc.recordId;
                  if (recordId == null) return;
                  if (doc.sourceType == 'note') {
                    await notesRepository.updateEmbedding(
                      recordId,
                      vec,
                      neuralModelId!,
                    );
                  } else if (doc.sourceType == 'memory') {
                    await memoryRepository.updateEmbedding(
                      recordId,
                      vec,
                      neuralModelId!,
                    );
                  }
                },
        );
        for (final hit in hits) {
          recalledSet.add(hit.document.content);
        }
      } catch (_) {
        // 本地检索异常不阻断主对话流程
      }

      final recalledList = recalledSet.toList(growable: false);
      completeRecalled(recalledList);
      completeAudit(
        RoutingAuditRecord(
          target: effectiveDecision.target,
          ruleLayer: effectiveDecision.ruleLayer,
          reason: effectiveDecision.reason,
          latencyUs: effectiveDecision.latencyUs,
          complexityScore: effectiveDecision.complexityScore,
          privacyLocked: effectiveDecision.privacyLocked,
          blockedPrivateNotesCount: blockedNotesCount,
          blockedPrivateMemoriesCount: blockedPrivateMemCount,
          uploadedMemorySnippets: effectiveUseLocal ? const [] : recalledList,
          ragBackend: ragBackend,
        ),
      );

      if (isCancelled || controller.isClosed) return;

      final outboundMessage = effectiveUseLocal
          ? message
          : (effectiveDecision.requiresRedaction
                ? HybridRouter.redactFinancialPlanningQuery(message)
                : HybridRouter.maskPiiForCloud(message));

      final delegate = effectiveUseLocal ? localEngine : cloudEngine;
      if (delegate is ContextualChatEngine) {
        innerHandle = delegate.sendMessageWithHistory(
          userId: userId,
          threadId: threadId,
          message: outboundMessage,
          memoryContext: recalledList,
          history: history,
        );
      } else {
        innerHandle = delegate.sendMessage(
          userId: userId,
          threadId: threadId,
          message: outboundMessage,
          memoryContext: recalledList,
        );
      }

      final completer = Completer<void>();
      activeCompleter = completer;
      sub = innerHandle!.stream.listen(
        (ev) {
          if (!isCancelled && !controller.isClosed) {
            controller.add(ev);
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!isCancelled && !controller.isClosed) {
            controller.addError(error, stackTrace);
          }
          if (!completer.isCompleted) completer.complete();
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete();
        },
      );
      await completer.future;
      await sub?.cancel();
      sub = null;
      if (!controller.isClosed) {
        await controller.close();
      }
    }

    unawaited(run());
    return ChatStreamHandle(
      stream: controller.stream,
      cancel: cancel,
      routeDecision: decision,
      recalledMemoriesFuture: recalledCompleter.future,
      routingAuditFuture: auditCompleter.future,
    );
  }

  @override
  ChatStreamHandle resumeAction({
    required String runId,
    required String threadId,
    required String actionId,
    required String idempotencyKey,
    required bool approved,
    required String status,
    required Map<String, Object?> result,
  }) {
    final cloud = cloudEngine;
    if (cloud is ResumableChatEngine) {
      return cloud.resumeAction(
        runId: runId,
        threadId: threadId,
        actionId: actionId,
        idempotencyKey: idempotencyKey,
        approved: approved,
        status: status,
        result: result,
      );
    }
    return ChatStreamHandle(
      stream: Stream.value(
        ErrorEvent(
          eventId: 0,
          runId: runId,
          code: 'UNSUPPORTED_RESUME',
          message: '当前推理引擎不支持客户端动作恢复。',
        ),
      ),
      cancel: () async {},
    );
  }
}
