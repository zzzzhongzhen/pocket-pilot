import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/models/local_model_info.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/hybrid_router.dart';
import 'package:pocket_pilot/services/hybrid_router_engine.dart';
import 'package:pocket_pilot/services/local_llm_bridge.dart';
import 'package:pocket_pilot/services/offline_hybrid_rag.dart';
import 'package:pocket_pilot/storage/local_memory_store.dart';
import 'package:pocket_pilot/storage/local_notes_store.dart';

class _RecordingChatEngine implements ChatEngine {
  _RecordingChatEngine(this.tag);
  final String tag;
  final List<String> receivedMessages = [];

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    receivedMessages.add(message);
    return ChatStreamHandle(
      stream: Stream<SseEvent>.fromIterable([
        DeltaEvent(eventId: 1, runId: 'r_$tag', text: 'ok:$tag'),
        DoneEvent(
          eventId: 2,
          runId: 'r_$tag',
          source: tag,
          latencyMs: 12,
          promptTokens: 4,
          completionTokens: 2,
        ),
      ]),
      cancel: () async {},
    );
  }
}

class _MockSemanticBridge implements LocalLlmBridge {
  @override
  Stream<NativeLlmEvent> get events => const Stream.empty();

  @override
  Future<void> loadModel({
    required String modelPath,
    int nCtx = 2048,
    int nThreads = 4,
  }) async {}

  @override
  Future<void> unloadModel() async {}

  @override
  Future<void> loadEmbeddingModel({
    required String modelPath,
    int nCtx = 512,
    int nThreads = 4,
  }) async {}

  @override
  Future<void> unloadEmbeddingModel() async {}

  @override
  Future<void> startGeneration({
    required String runId,
    required String prompt,
    int maxTokens = 512,
    double temperature = 0.45,
    double topP = 0.9,
    int topK = 40,
    double minP = 0.05,
    double repeatPenalty = 1.12,
    String? grammar,
  }) async {}

  @override
  Future<void> stopGeneration({required String runId}) async {}

  @override
  Future<Float32List?> embedText(String text) async {
    // 维度 4：前两维偏规划/旅行，后两维偏简单备忘/问候
    final isPlanning =
        text.contains('杭州') ||
        text.contains('手头') ||
        text.contains('旅行') ||
        text.contains('开销') ||
        text.contains('消费') ||
        text.contains('理财') ||
        text.contains('安排') ||
        text.contains('对比');
    if (isPlanning) {
      return Float32List.fromList([0.92, 0.38, 0.05, 0.02]);
    }
    return Float32List.fromList([0.05, 0.02, 0.90, 0.42]);
  }
}

void main() {
  group('M9e Redacted Cloud Planning & BGE Semantic Routing', () {
    test('HybridRouter routes financial + planning query to L1-redacted-cloud and redacts PII/amount', () {
      const router = HybridRouter();
      const raw = '我现在有工资卡6222021234567890123里有50000元，打算去杭州玩，帮我做一个规划';
      final decision = router.route(raw, isOffline: false, localModelReady: true);

      expect(decision.target, RouteTarget.cloud);
      expect(decision.ruleLayer, 'L1-redacted-cloud');
      expect(decision.requiresRedaction, isTrue);
      expect(decision.privacyLocked, isFalse);

      final redacted = HybridRouter.redactFinancialPlanningQuery(raw);
      expect(redacted, isNot(contains('6222021234567890123')));
      expect(redacted, isNot(contains('50000')));
      expect(redacted, contains('工资卡[已隐藏]'));
      expect(redacted, contains('[高额预算区间]'));
    });

    test('Hard-lock privacy phrases never leave device even with planning keywords', () {
      const router = HybridRouter();
      final d1 = router.route(
        '不要上传，我工资卡6222021234567890123有50000元帮我做个规划',
        isOffline: false,
        localModelReady: true,
      );
      expect(d1.target, RouteTarget.local);
      expect(d1.privacyLocked, isTrue);
      expect(d1.ruleLayer, 'L1-privacy');

      final d2 = router.route(
        '我身份证号是110101199001011234帮我做个行程规划',
        isOffline: false,
        localModelReady: true,
      );
      expect(d2.target, RouteTarget.local);
      expect(d2.privacyLocked, isTrue);
    });

    test('HybridRouterEngine strips card/amount before sending L1-redacted-cloud query to cloudEngine', () async {
      final cloud = _RecordingChatEngine('cloud');
      final local = _RecordingChatEngine('local');
      final notesStore = InMemoryNotesStore();
      await notesStore.addNote(
        content: '家里保险箱密码 8899',
        tags: const ['密码'],
      );

      final engine = HybridRouterEngine(
        router: const HybridRouter(),
        ragService: OfflineHybridRagService(),
        cloudEngine: cloud,
        localEngine: local,
        notesRepository: notesStore,
        memoryRepository: InMemoryMemoryStore(),
        localModelReadyResolver: () => true,
      );

      final handle = engine.sendMessage(
        userId: 'u1',
        threadId: 't1',
        message: '我现在有工资卡6222021234567890123里有50000元，打算去杭州玩，帮我做一个规划',
      );
      await handle.stream.toList();
      final audit = await handle.routingAuditFuture!;

      expect(local.receivedMessages, isEmpty);
      expect(cloud.receivedMessages.length, 1);
      expect(cloud.receivedMessages.first, isNot(contains('6222021234567890123')));
      expect(cloud.receivedMessages.first, isNot(contains('50000')));
      expect(audit.ruleLayer, 'L1-redacted-cloud');
      expect(audit.blockedPrivateNotesCount, 1);
    });

    test('HybridRouterEngine upgrades implicit colloquial planning via BGE SemanticRouter', () async {
      final cloud = _RecordingChatEngine('cloud');
      final local = _RecordingChatEngine('local');
      const embRecord = LocalModelRecord(
        spec: LocalModelSpec(
          id: 'bge-small-zh-v1.5',
          displayName: 'BGE Small ZH',
          fileName: 'bge.gguf',
          downloadUrl: '',
          estimatedBytes: 100,
          nCtx: 512,
          badge: 'Embedding',
          description: 'BGE',
          kind: LocalModelKind.embedding,
        ),
        status: ModelDownloadStatus.ready,
        localPath: '/tmp/bge.gguf',
      );

      final engine = HybridRouterEngine(
        router: const HybridRouter(),
        ragService: OfflineHybridRagService(),
        cloudEngine: cloud,
        localEngine: local,
        notesRepository: InMemoryNotesStore(),
        memoryRepository: InMemoryMemoryStore(),
        localModelReadyResolver: () => true,
        bridge: _MockSemanticBridge(),
        embeddingModelResolver: () => embRecord,
      );

      // 无显式“规划/预算/建议”关键词，正则 L2 为 L2-simple，BGE 语义路由应升级到云端
      final handle = engine.sendMessage(
        userId: 'u1',
        threadId: 't2',
        message: '手头有点紧，下周想去杭州逛两天',
      );
      await handle.stream.toList();
      final audit = await handle.routingAuditFuture!;

      expect(cloud.receivedMessages.length, 1);
      expect(local.receivedMessages, isEmpty);
      expect(audit.target, RouteTarget.cloud);
      expect(audit.ruleLayer, 'L2-semantic-bge');
    });
  });
}
