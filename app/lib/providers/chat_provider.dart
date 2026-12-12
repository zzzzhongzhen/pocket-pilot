import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_config.dart';
import '../models/calendar_event.dart';
import '../models/chat_event.dart';
import '../models/chat_message.dart';
import '../models/ledger_entry.dart';
import '../models/local_model_info.dart';
import '../models/private_note.dart';
import '../models/routing_audit.dart';
import '../models/reminder_item.dart';
import '../models/user_memory.dart';
import '../services/brief_weather_client.dart';
import '../services/chat_engine.dart';
import '../services/client_action_coordinator.dart';
import '../services/hybrid_router.dart';
import '../services/hybrid_router_engine.dart';
import '../services/local_intent_extractor.dart';
import '../services/local_llm_chat_engine.dart';
import '../services/morning_brief_analyzer.dart';
import '../services/multi_action_parser.dart';
import '../services/ocr_analyzer_client.dart';
import '../services/ocr_repository.dart';
import '../services/ocr_schedule_parser.dart';
import '../services/offline_hybrid_rag.dart';
import '../services/receipt_ocr_parser.dart';
import '../services/sse_chat_client.dart';
import '../storage/local_memory_store.dart';
import 'calendar_provider.dart';
import 'ledger_provider.dart';
import 'memory_provider.dart';
import 'notes_provider.dart';
import 'reminder_provider.dart';
import 'settings_provider.dart';
import 'shots_provider.dart';

final briefWeatherClientProvider = Provider<BriefWeatherClient>(
  (ref) => HttpBriefWeatherClient(),
);

final ocrRepositoryProvider = Provider<OcrRepository>(
  (ref) => MethodChannelOcrRepository(),
);

final ocrSemanticAnalyzerProvider = Provider<OcrSemanticAnalyzer>((ref) {
  final bridge = ref.watch(localLlmBridgeProvider);
  final localEngine = LocalLlmChatEngine(
    bridge: bridge,
    activeModelResolver: () => ref.read(settingsProvider).activeModel,
  );
  return HybridOcrSemanticAnalyzer(localEngine: localEngine);
});

final clientActionIdempotencyStoreProvider =
    Provider<ClientActionIdempotencyStore>(
      (ref) => SqfliteClientActionIdempotencyStore(),
    );

final clientActionCoordinatorProvider = Provider<ClientActionCoordinator>(
  (ref) => ClientActionCoordinator(
    calendarRepository: ref.watch(calendarRepositoryProvider),
    reminderRepository: ref.watch(reminderRepositoryProvider),
    ledgerRepository: ref.watch(localLedgerRepositoryProvider),
    shotsRepository: ref.watch(localShotsRepositoryProvider),
    idempotencyStore: ref.watch(clientActionIdempotencyStoreProvider),
  ),
);

/// 推理引擎依赖注入点：按设置页开关动态切换云端 SSE、端侧本地或 M3 智能端云路由器。
final chatEngineProvider = Provider<ChatEngine>((ref) {
  final mode = ref.watch(settingsProvider.select((s) => s.inferenceMode));
  final bridge = ref.watch(localLlmBridgeProvider);
  final localEngine = LocalLlmChatEngine(
    bridge: bridge,
    activeModelResolver: () => ref.read(settingsProvider).activeModel,
  );
  final cloudEngine = SseChatClient();

  if (mode == InferenceMode.localOnly) {
    return HybridRouterEngine(
      router: const HybridRouter(),
      ragService: ref.watch(offlineRagServiceProvider),
      cloudEngine: cloudEngine,
      localEngine: localEngine,
      notesRepository: ref.watch(notesRepositoryProvider),
      memoryRepository: ref.watch(memoryRepositoryProvider),
      localModelReadyResolver: () =>
          ref.read(settingsProvider).activeModel?.status ==
          ModelDownloadStatus.ready,
      bridge: bridge,
      embeddingModelResolver: () => ref.read(settingsProvider).embeddingModel,
      forceLocal: true,
    );
  }
  if (mode == InferenceMode.auto) {
    return HybridRouterEngine(
      router: const HybridRouter(),
      ragService: ref.watch(offlineRagServiceProvider),
      cloudEngine: cloudEngine,
      localEngine: localEngine,
      notesRepository: ref.watch(notesRepositoryProvider),
      memoryRepository: ref.watch(memoryRepositoryProvider),
      localModelReadyResolver: () =>
          ref.read(settingsProvider).activeModel?.status ==
          ModelDownloadStatus.ready,
      bridge: bridge,
      embeddingModelResolver: () => ref.read(settingsProvider).embeddingModel,
    );
  }
  return cloudEngine;
});

enum ChatConnectionState {
  idle,
  thinking,
  toolCalling,
  streaming,
  disconnected,
  stopped,
}

class ChatState {
  const ChatState({
    required this.threadId,
    this.messages = const [],
    this.connectionState = ChatConnectionState.idle,
    this.errorMessage,
    this.retryMessage,
  });

  final String threadId;
  final List<ChatMessage> messages;
  final ChatConnectionState connectionState;
  final String? errorMessage;
  final String? retryMessage;

  bool get isBusy =>
      connectionState == ChatConnectionState.thinking ||
      connectionState == ChatConnectionState.toolCalling ||
      connectionState == ChatConnectionState.streaming;

  ChatState copyWith({
    String? threadId,
    List<ChatMessage>? messages,
    ChatConnectionState? connectionState,
    String? errorMessage,
    bool clearError = false,
    String? retryMessage,
    bool clearRetry = false,
  }) {
    return ChatState(
      threadId: threadId ?? this.threadId,
      messages: messages ?? this.messages,
      connectionState: connectionState ?? this.connectionState,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      retryMessage: clearRetry ? null : (retryMessage ?? this.retryMessage),
    );
  }
}

class ChatNotifier extends Notifier<ChatState> {
  StreamSubscription<SseEvent>? _subscription;
  ChatStreamHandle? _activeHandle;
  int _msgSeq = 0;
  bool _isSending = false;
  bool _awaitingClientAction = false;

  @override
  ChatState build() {
    ref.onDispose(() {
      unawaited(_cleanupStream());
    });
    return ChatState(threadId: _generateThreadId());
  }

  String _generateThreadId() =>
      'thread_${DateTime.now().millisecondsSinceEpoch}';

  String _nextMessageId(String prefix) {
    _msgSeq += 1;
    return '${prefix}_$_msgSeq';
  }

  Future<void> _cleanupStream() async {
    final sub = _subscription;
    final handle = _activeHandle;
    _subscription = null;
    _activeHandle = null;
    await sub?.cancel();
    await handle?.cancel();
  }

  /// 发送一条用户消息并启动流式接收（同步 _isSending 守卫防快速双击并发穿透）。
  Future<void> sendMessage(String rawText) async {
    final text = rawText.trim();
    if (text.isEmpty || state.isBusy || _isSending) {
      return;
    }
    _isSending = true;

    try {
      await _cleanupStream();

      // M5a：采集当前会话最近对话轮次，透传给支持上下文的端侧引擎
      final priorHistory = <ChatHistoryTurn>[
        for (final m in state.messages)
          if (m.text.trim().isNotEmpty &&
              m.errorMessage == null &&
              m.morningBrief == null &&
              m.screenshotDraft == null)
            ChatHistoryTurn(
              role: m.role == ChatRole.user ? 'user' : 'assistant',
              content: m.text.trim(),
            ),
      ];

      final userMessage = ChatMessage(
        id: _nextMessageId('user'),
        role: ChatRole.user,
        text: text,
      );
      final assistantId = _nextMessageId('assistant');
      final assistantPlaceholder = ChatMessage(
        id: assistantId,
        role: ChatRole.assistant,
        text: '',
        isStreaming: true,
      );

      state = state.copyWith(
        messages: [...state.messages, userMessage, assistantPlaceholder],
        connectionState: ChatConnectionState.thinking,
        clearError: true,
        clearRetry: true,
      );

      // M9d · 自然语言单句记账快路径：直接写入本地账本，绝不误走私人备忘 save_note
      final quickLedger = ReceiptOcrParser().tryParseNaturalLedger(text);
      if (quickLedger != null) {
        final draft = quickLedger.toDraftEntry(source: LedgerEntrySource.manual);
        await ref.read(ledgerProvider.notifier).saveEntry(draft);
        final ledgerState = ref.read(ledgerProvider);
        final isIncome = draft.type == LedgerEntryType.income;
        final typeLabel = isIncome ? '收入' : '支出';
        final budgetHint = (!isIncome && ledgerState.profile.monthlyBudget > 0)
            ? '\n本月累计支出 ¥${ledgerState.totalExpenseThisMonth.toStringAsFixed(2)}，剩余预算 ¥${ledgerState.remainingBudget.toStringAsFixed(2)}。'
            : '';

        _updateMessage(
          assistantId,
          (msg) => msg.copyWith(
            text:
                '已记入账本：$typeLabel **¥${draft.amount.toStringAsFixed(2)}**（${draft.merchant} · ${draft.category}）。$budgetHint\n可在底部「账本」Tab 查看或编辑明细。',
            isStreaming: false,
            source: 'local',
            routeReason: '本地记账快路径，直连账本',
            routingAudit: const RoutingAuditRecord(
              target: RouteTarget.local,
              ruleLayer: 'L1-ledger',
              reason: '自然语言单句记账，本地直接入账',
              latencyUs: 0,
              complexityScore: 0.05,
              privacyLocked: true,
            ),
          ),
        );
        state = state.copyWith(connectionState: ChatConnectionState.idle);
        return;
      }

      // M9d/M9f · 端侧 GBNF 语法约束意图抽取（当走端侧且本地模型就绪时，先识别待办/记账并直接落地）
      final handledByGbnf = await _tryLocalGbnfIntentExecution(
        text: text,
        assistantId: assistantId,
      );
      if (handledByGbnf) {
        state = state.copyWith(connectionState: ChatConnectionState.idle);
        return;
      }

      final engine = ref.read(chatEngineProvider);
      final handle = engine is ContextualChatEngine
          ? engine.sendMessageWithHistory(
              userId: AppConfig.defaultUserId,
              threadId: state.threadId,
              message: text,
              history: priorHistory,
            )
          : engine.sendMessage(
              userId: AppConfig.defaultUserId,
              threadId: state.threadId,
              message: text,
            );
      _activeHandle = handle;

      // M3：与路由隐私判定同源，若本次命中隐私红线则强制标记 isPrivate=true，杜绝隐私逃逸
      final forcePrivate = handle.routeDecision?.privacyLocked ?? false;
      unawaited(
        ref.read(memoryProvider.notifier).extractAndSaveFromMessage(
          text,
          forcePrivate: forcePrivate,
        ),
      );

      if (handle.routeDecision != null) {
        final rd = handle.routeDecision!;
        _updateMessage(
          assistantId,
          (msg) => msg.copyWith(
            routeReason: rd.reason,
            routingAudit: RoutingAuditRecord(
              target: rd.target,
              ruleLayer: rd.ruleLayer,
              reason: rd.reason,
              latencyUs: rd.latencyUs,
              complexityScore: rd.complexityScore,
              privacyLocked: rd.privacyLocked,
            ),
          ),
        );
      }

      final auditFuture = handle.routingAuditFuture;
      if (auditFuture != null) {
        unawaited(
          auditFuture.then((audit) {
            _updateMessage(
              assistantId,
              (msg) => msg.copyWith(routingAudit: audit),
            );
          }),
        );
      }

      final recalledFuture = handle.recalledMemoriesFuture;
      if (recalledFuture != null) {
        unawaited(
          recalledFuture.then((recalled) {
            if (recalled.isNotEmpty) {
              _updateMessage(
                assistantId,
                (msg) => msg.copyWith(recalledMemories: recalled),
              );
            }
          }),
        );
      }

      _awaitingClientAction = false;
      _subscription = handle.stream.listen(
        (event) => _handleEvent(assistantId, event, originalPrompt: text),
        onError: (Object error, StackTrace stackTrace) {
          _handleTransportFailure(
            assistantId,
            errorMessage: '连接中断：$error',
            originalPrompt: text,
          );
        },
        onDone: () {
          // 若是因等待客户端动作（M4b/M4c）而正常结束本波 SSE 流，不视为断网失败
          if (_awaitingClientAction) {
            _subscription = null;
            _activeHandle = null;
            return;
          }
          // 如果未收到 done/error 帧就意外断流，保留已收到的半截文字并提示可重试
          if (state.isBusy) {
            _updateMessage(
              assistantId,
              (msg) => msg.copyWith(isStreaming: false),
            );
            state = state.copyWith(
              connectionState: ChatConnectionState.disconnected,
              errorMessage: '网络连接已断开，已保留已收到的内容。',
              retryMessage: text,
            );
          }
          _subscription = null;
          _activeHandle = null;
        },
        cancelOnError: true,
      );
    } finally {
      _isSending = false;
    }
  }

  /// 中途主动停止生成：立即断开底层流并标记当前气泡为已停止。
  Future<void> stop() async {
    if (!state.isBusy) {
      return;
    }
    await _cleanupStream();
    final updated = [
      for (final msg in state.messages)
        if (msg.isStreaming)
          msg.copyWith(isStreaming: false, isStopped: true)
        else
          msg,
    ];
    state = state.copyWith(
      messages: updated,
      connectionState: ChatConnectionState.stopped,
    );
  }

  /// 断网或异常后一键重发上一条消息。
  Future<void> retryLastMessage() async {
    final prompt = state.retryMessage;
    if (prompt == null || prompt.isEmpty || state.isBusy) {
      return;
    }
    await sendMessage(prompt);
  }

  /// 开启全新对话（切换新的 thread_id，LangGraph Checkpointer 会开启空白上下文）。
  Future<void> startNewThread() async {
    await _cleanupStream();
    state = ChatState(threadId: _generateThreadId());
  }

  void _handleEvent(
    String assistantId,
    SseEvent event, {
    required String originalPrompt,
  }) {
    switch (event) {
      case StatusEvent(:final stage):
        final nextConn = switch (stage) {
          'tool_calling' => ChatConnectionState.toolCalling,
          'summarizing' => ChatConnectionState.streaming,
          _ => ChatConnectionState.thinking,
        };
        state = state.copyWith(connectionState: nextConn);

      case PlanUpdateEvent(:final goal, :final steps):
        _updateMessage(
          assistantId,
          (msg) => msg.copyWith(
            planGoal: goal.isNotEmpty ? goal : msg.planGoal,
            planSteps: steps,
          ),
        );

      case ToolStartEvent(:final tool, :final args):
        _updateMessage(
          assistantId,
          (msg) => msg.copyWith(
            toolCalls: [
              ...msg.toolCalls,
              ToolCallRecord(tool: tool, args: args),
            ],
          ),
        );
        state = state.copyWith(connectionState: ChatConnectionState.toolCalling);

      case ToolEndEvent(:final tool, :final result):
        _updateMessage(assistantId, (msg) {
          final updatedTools = [...msg.toolCalls];
          final idx = updatedTools.lastIndexWhere(
            (item) => item.tool == tool && !item.isCompleted,
          );
          if (idx >= 0) {
            updatedTools[idx] = updatedTools[idx].copyWith(
              result: result,
              isCompleted: true,
            );
          } else {
            updatedTools.add(
              ToolCallRecord(
                tool: tool,
                args: const {},
                result: result,
                isCompleted: true,
              ),
            );
          }
          return msg.copyWith(toolCalls: updatedTools);
        });

      case DeltaEvent(:final text):
        if (text.isEmpty) return;
        _updateMessage(
          assistantId,
          (msg) => msg.copyWith(text: msg.text + text),
        );
        if (state.connectionState != ChatConnectionState.streaming) {
          state = state.copyWith(connectionState: ChatConnectionState.streaming);
        }

      case ActionRequiredEvent():
        _awaitingClientAction = true;
        if (event.kind == ActionRequiredKind.clientTool) {
          unawaited(
            _handleAutoClientTool(
              assistantId: assistantId,
              event: event,
              originalPrompt: originalPrompt,
            ),
          );
        } else {
          // M4c：服务端 LangGraph interrupt 强制挂起，渲染高危审批卡等待用户明确点击
          _updateMessage(
            assistantId,
            (msg) => msg.copyWith(
              isStreaming: false,
              pendingApproval: PendingApprovalState(
                event: event,
                originalPrompt: originalPrompt,
              ),
            ),
          );
          state = state.copyWith(connectionState: ChatConnectionState.idle);
        }

      case ErrorEvent(:final code, :final message):
        if (code == 'MODEL_NOT_DOWNLOADED') {
          _updateMessage(
            assistantId,
            (msg) => msg.copyWith(
              text: message,
              isStreaming: false,
              needsModelDownload: true,
            ),
          );
          state = state.copyWith(
            connectionState: ChatConnectionState.idle,
            clearError: true,
            clearRetry: true,
          );
          unawaited(_cleanupStream());
          return;
        }
        _handleTransportFailure(
          assistantId,
          errorMessage: message,
          originalPrompt: originalPrompt,
        );

      case DoneEvent(
        :final source,
        :final latencyMs,
        :final ttftMs,
        :final tokensPerSecond,
      ):
        final existingEvents = ref.read(calendarProvider).events;
        _updateMessage(assistantId, (msg) {
          final bundle =
              MultiActionParser.tryExtractFromAssistantJson(
                msg.text,
                existingEvents: existingEvents,
              ) ??
              MultiActionParser.tryParseFromUserText(
                originalPrompt,
                existingEvents: existingEvents,
              );
          final draft = bundle == null
              ? NoteDraft.tryExtractFromText(msg.text)
              : null;
          return msg.copyWith(
            source: source,
            latencyMs: latencyMs,
            ttftMs: ttftMs,
            tokensPerSecond: tokensPerSecond,
            isStreaming: false,
            noteDraft: draft,
            multiActionBundle: bundle,
          );
        });
        state = state.copyWith(
          connectionState: ChatConnectionState.idle,
          clearError: true,
          clearRetry: true,
        );
    }
  }

  /// M4b：自动静默执行只读脱敏客户端工具（如计算空闲时段）并调 `/resume` 续接流式回复。
  Future<void> _handleAutoClientTool({
    required String assistantId,
    required ActionRequiredEvent event,
    required String originalPrompt,
  }) async {
    _updateMessage(
      assistantId,
      (msg) => msg.copyWith(
        toolCalls: [
          ...msg.toolCalls,
          ToolCallRecord(tool: event.tool, args: event.args),
        ],
      ),
    );
    state = state.copyWith(connectionState: ChatConnectionState.toolCalling);

    final coordinator = ref.read(clientActionCoordinatorProvider);
    final outcome = await coordinator.executeReadOnlyTool(event);

    _updateMessage(assistantId, (msg) {
      final updatedTools = [...msg.toolCalls];
      final idx = updatedTools.lastIndexWhere(
        (item) => item.tool == event.tool && !item.isCompleted,
      );
      final summary = switch (outcome.status) {
        'ok' when event.tool == 'get_schedule_and_tasks_snapshot' =>
          '已采集本地日程与待办快照',
        'ok' when event.tool == 'search_calendar_events' => '已检索本地匹配日程',
        'ok' => '已在本地完成空闲时段脱敏计算（不含日程标题）',
        'timeout' => '本地日历读取超时，已降级通知云端',
        'permission_denied' => '未授予日历权限，已降级通知云端',
        _ => '本地计算降级（${outcome.status}）',
      };
      if (idx >= 0) {
        updatedTools[idx] = updatedTools[idx].copyWith(
          result: summary,
          isCompleted: true,
        );
      }
      return msg.copyWith(toolCalls: updatedTools);
    });

    await _resumeCloudStream(
      assistantId: assistantId,
      event: event,
      outcome: outcome,
      originalPrompt: originalPrompt,
    );
  }

  Future<void> _resumeCloudStream({
    required String assistantId,
    required ActionRequiredEvent event,
    required ClientActionOutcome outcome,
    required String originalPrompt,
  }) async {
    final engine = ref.read(chatEngineProvider);
    if (engine is! ResumableChatEngine) {
      _handleTransportFailure(
        assistantId,
        errorMessage: '当前模式不支持云端动作恢复。',
        originalPrompt: originalPrompt,
      );
      return;
    }

    await _cleanupStream();
    _awaitingClientAction = false;
    state = state.copyWith(connectionState: ChatConnectionState.thinking);

    final resumedHandle = engine.resumeAction(
      runId: event.runId,
      threadId: state.threadId,
      actionId: event.actionId,
      idempotencyKey: event.idempotencyKey,
      approved: outcome.approved,
      status: outcome.status,
      result: outcome.result,
    );
    _activeHandle = resumedHandle;
    _subscription = resumedHandle.stream.listen(
      (ev) => _handleEvent(assistantId, ev, originalPrompt: originalPrompt),
      onError: (Object error, StackTrace stackTrace) {
        _handleTransportFailure(
          assistantId,
          errorMessage: '恢复连接中断：$error',
          originalPrompt: originalPrompt,
        );
      },
      onDone: () {
        if (_awaitingClientAction) {
          _subscription = null;
          _activeHandle = null;
          return;
        }
        if (state.isBusy) {
          _updateMessage(
            assistantId,
            (msg) => msg.copyWith(isStreaming: false),
          );
          state = state.copyWith(
            connectionState: ChatConnectionState.disconnected,
            errorMessage: '恢复流连接已断开，请重试。',
            retryMessage: originalPrompt,
          );
        }
        _subscription = null;
        _activeHandle = null;
      },
      cancelOnError: true,
    );
  }

  /// M4c/M7b：用户在审批卡上点击【确认执行】或【取消操作】（带幂等防连点守卫，支持批量重排勾选子集）。
  Future<void> resolvePendingApproval(
    String messageId, {
    required bool approved,
    Set<String>? selectedOpIds,
  }) async {
    final target = state.messages.where((m) => m.id == messageId).firstOrNull;
    final approval = target?.pendingApproval;
    if (approval == null || approval.decision != ApprovalDecisionStatus.pending) {
      return;
    }

    _updateMessage(
      messageId,
      (msg) => msg.copyWith(
        isStreaming: true,
        pendingApproval: approval.copyWith(
          decision: ApprovalDecisionStatus.executing,
        ),
      ),
    );

    final coordinator = ref.read(clientActionCoordinatorProvider);
    final outcome = await coordinator.executeApprovalDecision(
      approval.event,
      approved: approved,
      selectedOpIds: selectedOpIds,
    );

    String? execSummary;
    if (approval.event.kind == ActionRequiredKind.budgetActionApproval) {
      if (!approved || outcome.status == 'cancelled') {
        execSummary = '已取消本次方案落地';
      } else if (outcome.status == 'ok') {
        final cnt = (outcome.result['executed_count'] as num?)?.toInt() ?? 0;
        execSummary = '已批准并成功落地 $cnt 项预算/提醒动作';
      } else {
        execSummary = '执行未完成：${outcome.result['message'] ?? outcome.status}';
      }
    }

    _updateMessage(
      messageId,
      (msg) => msg.copyWith(
        pendingApproval: approval.copyWith(
          decision: approved && outcome.status == 'ok'
              ? ApprovalDecisionStatus.approved
              : (approved ? ApprovalDecisionStatus.cancelled : ApprovalDecisionStatus.cancelled),
          executionSummary: execSummary,
        ),
      ),
    );

    if (approved && outcome.status == 'ok') {
      unawaited(ref.read(calendarProvider.notifier).refresh());
      unawaited(ref.read(reminderProvider.notifier).refresh());
      unawaited(ref.read(ledgerProvider.notifier).load());
    }

    await _resumeCloudStream(
      assistantId: messageId,
      event: approval.event,
      outcome: outcome,
      originalPrompt: approval.originalPrompt,
    );
  }

  /// M4e：一键生成今日晨间简报（确定性撞车 + 带伞规则；尊重端云模式与用户居住地记忆；无日程严禁编造）。
  Future<void> generateMorningBrief({String? city}) async {
    if (state.isBusy || _isSending) return;
    final sw = Stopwatch()..start();
    final now = DateTime.now();
    final dayStart = DateTime(now.year, now.month, now.day);
    final dayEnd = dayStart.add(const Duration(days: 1));

    final calRepo = ref.read(calendarRepositoryProvider);
    var calendarGranted = false;
    var todayEvents = <CalendarEventItem>[];
    try {
      final perm = await calRepo.getPermissionStatus();
      calendarGranted = perm.isGranted;
      if (calendarGranted) {
        todayEvents = await calRepo.listEvents(start: dayStart, end: dayEnd);
      }
    } catch (_) {
      calendarGranted = false;
    }

    var pendingNotesCount = 0;
    try {
      final notes = await ref.read(notesRepositoryProvider).listNotes();
      pendingNotesCount = notes.length;
    } catch (_) {}

    // 优先根据用户长期记忆中的居住地匹配城市，默认深圳
    var targetCity = city ?? '深圳';
    if (city == null) {
      try {
        final memories = await ref.read(memoryRepositoryProvider).listMemories();
        for (final m in memories) {
          for (final supported in const ['北京', '上海', '深圳', '广州', '杭州']) {
            if (m.content.contains(supported)) {
              targetCity = supported;
              break;
            }
          }
        }
      } catch (_) {}
    }

    final mode = ref.read(settingsProvider).inferenceMode;
    DailyWeatherSnapshot? weather;
    String? weatherReason;
    if (mode == InferenceMode.localOnly) {
      weatherReason = '仅本地隐私模式 · 不联网查天气';
    } else {
      final weatherRes = await ref
          .read(briefWeatherClientProvider)
          .fetchDailyWeatherResult(city: targetCity);
      weather = weatherRes.snapshot;
      weatherReason = weatherRes.failureReason;
    }

    // 聚合未完成与已过期系统提醒事项（直接读取已同步的 reminderProvider 状态，零额外延迟）
    final remState = ref.read(reminderProvider);
    final pendingReminders = remState.pendingItems;
    final overdueReminders = remState.overdueItems;

    final report = MorningBriefAnalyzer.analyze(
      date: dayStart,
      events: todayEvents,
      weather: weather,
      weatherUnavailableReason: weatherReason,
      pendingNotesCount: pendingNotesCount,
      calendarGranted: calendarGranted,
      overdueReminders: overdueReminders,
      pendingReminders: pendingReminders,
    );
    sw.stop();

    final assistantId = _nextMessageId('assistant');
    final briefMsg = ChatMessage(
      id: assistantId,
      role: ChatRole.assistant,
      text: '',
      source: weather == null ? 'local' : 'cloud',
      latencyMs: sw.elapsedMilliseconds,
      routeReason: '确定性排雷引擎（撞车+气象规则）',
      morningBrief: report,
    );

    state = state.copyWith(
      messages: [...state.messages, briefMsg],
      connectionState: ChatConnectionState.idle,
      clearError: true,
    );
  }

  /// M4d+：离线 Vision OCR + 策略 A 端云分级语义理解 + 写前确定性冲突检测与长期记忆召回（原图永不出端）。
  Future<void> importScreenshotForOcr() async {
    if (state.isBusy || _isSending) return;
    try {
      final ocr = await ref.read(ocrRepositoryProvider).pickAndRecognizeText();
      if (ocr.cancelled) return;
      await processOcrResult(ocr);
    } catch (err) {
      state = state.copyWith(errorMessage: '离线截图识别失败：$err');
    }
  }

  /// 发送输入框挂载的截图附件（可配用户附言；纯图走离线解析卡片，图文混合走智能分析）。
  Future<void> sendScreenshotAttachment({
    required OcrResult ocr,
    String userPrompt = '',
  }) async {
    final trimmedPrompt = userPrompt.trim();
    if (trimmedPrompt.isNotEmpty) {
      final ocrText = ocr.text.trim();
      final combined = ocrText.isEmpty
          ? trimmedPrompt
          : '$trimmedPrompt\n\n【附加截图离线识别内容】\n$ocrText';
      await sendMessage(combined);
      return;
    }
    await processOcrResult(ocr);
  }

  Future<void> processOcrResult(OcrResult ocr) async {
    if (state.isBusy || _isSending || ocr.cancelled) return;
    final sw = Stopwatch()..start();
    try {
      final now = DateTime.now();
      var draft = OcrScheduleParser.parse(
        ocr.text,
        now: now,
        confidence: ocr.confidence,
      );
      final isPrivate = HybridRouter.isPrivacySensitive(ocr.text);
      final settings = ref.read(settingsProvider);
      final mode = settings.inferenceMode;
      final localModelReady =
          settings.activeModel?.status == ModelDownloadStatus.ready;

      // 1. 检索关联长期记忆（隐私或仅本地模式可召回全部本地记忆；云端仅传非敏感记忆）
      final recalledMemories = <String>[];
      try {
        final includePrivateMem = isPrivate || mode == InferenceMode.localOnly;
        final mems = await ref
            .read(memoryRepositoryProvider)
            .listMemories(includePrivate: includePrivateMem);
        final corpus = [for (final m in mems) RagDocument.fromMemory(m)];
        final hits = ref
            .read(offlineRagServiceProvider)
            .search(
              query: ocr.text,
              corpus: corpus,
              topK: 3,
              includePrivate: includePrivateMem,
            );
        for (final h in hits) {
          recalledMemories.add(h.document.content);
        }
      } catch (_) {}

      // 2. 拉取目标日期系统日历用于写前冲突检测与脱敏忙碌槽
      final calRepo = ref.read(calendarRepositoryProvider);
      var calGranted = false;
      var dayEvents = <CalendarEventItem>[];
      try {
        final perm = await calRepo.getPermissionStatus();
        calGranted = perm.isGranted;
        if (calGranted) {
          final dStart = DateTime(
            draft.start.year,
            draft.start.month,
            draft.start.day,
          );
          dayEvents = await calRepo.listEvents(
            start: dStart,
            end: dStart.add(const Duration(days: 2)),
          );
        }
      } catch (_) {
        calGranted = false;
      }

      // 3. 策略 A 大模型语义理解（残缺乱码跳过云端直接降级手动编辑；隐私/离线 0 网络请求）
      var analysisSource = 'local_rule';
      final llmMemoryCandidates = <ExtractedMemory>[];
      if (!draft.isDegraded) {
        final busySlots = [
          for (final e in dayEvents)
            if (!e.isAllDay) (start: e.start, end: e.end),
        ];
        final semantic = await ref
            .read(ocrSemanticAnalyzerProvider)
            .analyze(
              rawOcrText: ocr.text,
              now: now,
              mode: mode,
              localModelReady: localModelReady,
              memoryContext: recalledMemories,
              busySlots: busySlots,
            );
        if (semantic != null) {
          analysisSource = semantic.source;
          llmMemoryCandidates.addAll(semantic.memoryCandidates);
          draft = draft.copyWith(
            title: semantic.title,
            start: semantic.start ?? draft.start,
            end: semantic.end ?? draft.end,
            location: (semantic.location != null && semantic.location!.isNotEmpty)
                ? semantic.location
                : draft.location,
            semanticSummary: semantic.summary,
            aiAdvice: semantic.advice,
            analysisSource: semantic.source,
            isDegraded: semantic.start != null ? false : draft.isDegraded,
            clearDegradedReason: semantic.start != null,
          );
          // 若 LLM 修正了日期，重新拉取该日系统日程以精准查撞车
          if (calGranted && semantic.start != null) {
            try {
              final dStart = DateTime(
                draft.start.year,
                draft.start.month,
                draft.start.day,
              );
              dayEvents = await calRepo.listEvents(
                start: dStart,
                end: dStart.add(const Duration(days: 1)),
              );
            } catch (_) {}
          }
        }
      }

      // 4. 固定代码精确判定是否与现有日程撞车（绝不由 LLM 瞎猜）
      var conflicts = const <CalendarConflict>[];
      String conflictNote;
      if (!calGranted) {
        conflictNote = '未开启日历权限，暂无法自动检查日程冲突';
      } else {
        final probe = CalendarEventItem(
          eventId: '__ocr_draft__',
          title: draft.title,
          start: draft.start,
          end: draft.end,
        );
        final allDetected = CalendarConflictDetector.detect([...dayEvents, probe]);
        conflicts = allDetected.conflicts
            .where(
              (c) =>
                  c.first.eventId == '__ocr_draft__' ||
                  c.second.eventId == '__ocr_draft__',
            )
            .toList();
        conflictNote = conflicts.isEmpty
            ? '已核对系统日历：该时段无时间冲突'
            : '检测到 ${conflicts.length} 处日程时间冲突，建议调整后再写入';
      }

      // 5. 合并规则抽取与大模型抽取的长期记忆候选
      final ruleMemories = MemoryExtractor.extract(
        ocr.text,
        forcePrivate: isPrivate,
      );
      final combinedMemories = <ExtractedMemory>[
        ...ruleMemories,
        ...llmMemoryCandidates,
      ];

      // 兜底写前本地建议（当隐私锁本地且未下载 GGUF 模型或离线时依然给出清晰提示）
      String? finalAdvice = draft.aiAdvice;
      if (finalAdvice == null || finalAdvice.isEmpty) {
        final adviceParts = <String>[];
        if (conflicts.isNotEmpty) {
          final firstConflict = conflicts.first;
          final other = firstConflict.first.eventId == '__ocr_draft__'
              ? firstConflict.second
              : firstConflict.first;
          adviceParts.add(
            '与已有日程「${other.title}」重叠 ${firstConflict.overlapMinutes} 分钟，建议先协调改期。',
          );
        }
        if (recalledMemories.isNotEmpty) {
          adviceParts.add('结合你的历史记忆（${recalledMemories.first}），可提前做好对应准备。');
        }
        if (isPrivate && !localModelReady) {
          adviceParts.add('截图含隐私内容已锁在本地（下载端侧 Qwen 模型可开启本地大模型语义解读）。');
        }
        if (adviceParts.isNotEmpty) {
          finalAdvice = adviceParts.join(' ');
        }
      }

      draft = draft.copyWith(
        analysisSource: analysisSource,
        conflicts: conflicts,
        conflictCheckNote: conflictNote,
        recalledMemories: recalledMemories,
        memoryCandidates: combinedMemories,
        aiAdvice: finalAdvice,
      );

      sw.stop();
      final assistantId = _nextMessageId('assistant');
      final routeLabel = switch (analysisSource) {
        'cloud_llm' => '离线 Vision OCR · 云端脱敏语义分析',
        'local_llm' => '离线 Vision OCR · 端侧 Qwen 语义分析',
        _ => '离线 Vision OCR · 原图不出端',
      };
      final msg = ChatMessage(
        id: assistantId,
        role: ChatRole.assistant,
        text: '',
        source: analysisSource == 'cloud_llm' ? 'cloud' : 'local',
        latencyMs: sw.elapsedMilliseconds,
        routeReason: routeLabel,
        recalledMemories: recalledMemories,
        screenshotDraft: draft,
      );
      state = state.copyWith(
        messages: [...state.messages, msg],
        connectionState: ChatConnectionState.idle,
        clearError: true,
      );
    } on NativeActionException catch (e) {
      final assistantId = _nextMessageId('assistant');
      state = state.copyWith(
        messages: [
          ...state.messages,
          ChatMessage(
            id: assistantId,
            role: ChatRole.assistant,
            text: e.message,
            source: 'local',
          ),
        ],
      );
    }
  }

  void updateScreenshotDraft(
    String messageId, {
    String? title,
    String? location,
  }) {
    _updateMessage(messageId, (msg) {
      final draft = msg.screenshotDraft;
      if (draft == null) return msg;
      return msg.copyWith(
        screenshotDraft: draft.copyWith(title: title, location: location),
      );
    });
  }

  Future<void> openCalendarSystemSettings() async {
    await ref.read(calendarProvider.notifier).openSystemSettings();
  }

  Future<void> saveScreenshotDraftToCalendar(
    String messageId, {
    bool alsoCreateReminder = false,
  }) async {
    final target = state.messages.where((m) => m.id == messageId).firstOrNull;
    final draft = target?.screenshotDraft;
    if (draft == null || draft.isCalendarSaved) return;

    final calRepo = ref.read(calendarRepositoryProvider);
    var perm = await calRepo.getPermissionStatus();
    if (perm == CalendarPermissionStatus.notDetermined) {
      perm = await calRepo.requestPermission();
    }

    if (perm == CalendarPermissionStatus.denied ||
        perm == CalendarPermissionStatus.restricted) {
      _updateMessage(
        messageId,
        (msg) => msg.copyWith(
          screenshotDraft: draft.copyWith(
            calendarFeedback: '未开启系统日历权限，无法写入日程，请前往系统设置开启',
            needsPermissionSettings: true,
          ),
        ),
      );
      return;
    }

    if (perm == CalendarPermissionStatus.unsupported) {
      _updateMessage(
        messageId,
        (msg) => msg.copyWith(
          screenshotDraft: draft.copyWith(
            calendarFeedback: '当前平台暂不支持写入系统日历（本期仅支持 iOS）',
            needsPermissionSettings: false,
          ),
        ),
      );
      return;
    }

    try {
      await calRepo.createEvent(
        draft.toCalendarDraft(),
        idempotencyKey: 'ocr_cal_$messageId',
      );
      unawaited(ref.read(calendarProvider.notifier).refresh());

      // M6c 场景 2：勾选后一步同步写入提前 30 分钟行前提醒事项
      if (alsoCreateReminder) {
        try {
          final remRepo = ref.read(reminderRepositoryProvider);
          var remPerm = await remRepo.getPermissionStatus();
          if (remPerm == ReminderPermissionStatus.notDetermined) {
            remPerm = await remRepo.requestPermission();
          }
          if (remPerm.isGranted) {
            await remRepo.createReminder(
              ReminderDraft(
                title: '行前提醒：${draft.title}',
                dueDate: draft.start.subtract(const Duration(minutes: 30)),
                notes: draft.location,
              ),
              idempotencyKey: 'ocr_rem_$messageId',
            );
            unawaited(ref.read(reminderProvider.notifier).refresh());
          }
        } catch (_) {}
      }

      // 同步沉淀长期记忆，越用越懂用户
      var savedMemCount = 0;
      if (draft.memoryCandidates.isNotEmpty) {
        final memRepo = ref.read(memoryRepositoryProvider);
        for (final candidate in draft.memoryCandidates) {
          try {
            await memRepo.upsertMemory(candidate);
            savedMemCount += 1;
          } catch (_) {}
        }
        if (savedMemCount > 0) {
          unawaited(ref.read(memoryProvider.notifier).loadMemories());
        }
      }

      _updateMessage(
        messageId,
        (msg) => msg.copyWith(
          screenshotDraft: draft.copyWith(
            isCalendarSaved: true,
            savedMemoriesCount: savedMemCount,
            clearCalendarFeedback: true,
            needsPermissionSettings: false,
          ),
        ),
      );
    } on NativeActionException catch (e) {
      _updateMessage(
        messageId,
        (msg) => msg.copyWith(
          screenshotDraft: draft.copyWith(
            calendarFeedback: '写入日历失败：${e.message}',
            needsPermissionSettings: e.code == 'PERMISSION_DENIED',
          ),
        ),
      );
    } catch (e) {
      _updateMessage(
        messageId,
        (msg) => msg.copyWith(
          screenshotDraft: draft.copyWith(
            calendarFeedback: '写入日历失败：$e',
            needsPermissionSettings: false,
          ),
        ),
      );
    }
  }

  Future<void> saveScreenshotDraftToNote(String messageId) async {
    final target = state.messages.where((m) => m.id == messageId).firstOrNull;
    final draft = target?.screenshotDraft;
    if (draft == null || draft.isNoteSaved) return;
    final content = draft.noteContent ?? draft.rawText;
    if (content.trim().isEmpty) return;
    await ref.read(notesProvider.notifier).addNote(
      content: content.trim(),
      tags: const ['截图OCR'],
    );
    _updateMessage(
      messageId,
      (msg) => msg.copyWith(
        screenshotDraft: draft.copyWith(isNoteSaved: true),
      ),
    );
  }

  /// M6c 场景 1：勾选或取消组合行动卡中的单项。
  void toggleMultiActionSelection(
    String messageId, {
    int? calendarIndex,
    int? reminderIndex,
    int? memoryIndex,
    required bool selected,
  }) {
    _updateMessage(messageId, (msg) {
      final b = msg.multiActionBundle;
      if (b == null) return msg;
      final cals = [...b.calendarEvents];
      final rems = [...b.reminders];
      final mems = [...b.memories];
      if (calendarIndex != null && calendarIndex < cals.length) {
        cals[calendarIndex] = cals[calendarIndex].copyWith(selected: selected);
      }
      if (reminderIndex != null && reminderIndex < rems.length) {
        rems[reminderIndex] = rems[reminderIndex].copyWith(selected: selected);
      }
      if (memoryIndex != null && memoryIndex < mems.length) {
        mems[memoryIndex] = mems[memoryIndex].copyWith(selected: selected);
      }
      return msg.copyWith(
        multiActionBundle: b.copyWith(
          calendarEvents: cals,
          reminders: rems,
          memories: mems,
        ),
      );
    });
  }

  /// M6c 场景 1：一键把组合行动卡中勾选的日程 + 提醒事项 + 长期记忆并行幂等落地。
  Future<void> executeMultiActionBundle(String messageId) async {
    final target = state.messages.where((m) => m.id == messageId).firstOrNull;
    final bundle = target?.multiActionBundle;
    if (bundle == null || bundle.isExecuting || bundle.allSelectedSaved) return;

    _updateMessage(
      messageId,
      (msg) => msg.copyWith(
        multiActionBundle: bundle.copyWith(
          isExecuting: true,
          clearFeedback: true,
        ),
      ),
    );

    final cals = [...bundle.calendarEvents];
    final rems = [...bundle.reminders];
    final mems = [...bundle.memories];
    final errors = <String>[];

    // 1. 写入系统日历
    final calRepo = ref.read(calendarRepositoryProvider);
    for (var i = 0; i < cals.length; i++) {
      final item = cals[i];
      if (!item.selected || item.isSaved) continue;
      try {
        var perm = await calRepo.getPermissionStatus();
        if (perm == CalendarPermissionStatus.notDetermined) {
          perm = await calRepo.requestPermission();
        }
        if (!perm.isGranted) {
          errors.add('日历未授权');
          break;
        }
        await calRepo.createEvent(
          item.toDraft(),
          idempotencyKey: 'bundle_cal_${messageId}_$i',
        );
        cals[i] = item.copyWith(isSaved: true);
      } catch (e) {
        errors.add('日程写入失败：$e');
      }
    }

    // 2. 写入系统提醒事项
    final remRepo = ref.read(reminderRepositoryProvider);
    for (var i = 0; i < rems.length; i++) {
      final item = rems[i];
      if (!item.selected || item.isSaved) continue;
      try {
        var perm = await remRepo.getPermissionStatus();
        if (perm == ReminderPermissionStatus.notDetermined) {
          perm = await remRepo.requestPermission();
        }
        if (!perm.isGranted) {
          errors.add('提醒事项未授权');
          break;
        }
        await remRepo.createReminder(
          item.toDraft(),
          idempotencyKey: 'bundle_rem_${messageId}_$i',
        );
        rems[i] = item.copyWith(isSaved: true);
      } catch (e) {
        errors.add('提醒写入失败：$e');
      }
    }

    // 3. 写入长期记忆（隐私标记自动走本地不外发）
    final memRepo = ref.read(memoryRepositoryProvider);
    for (var i = 0; i < mems.length; i++) {
      final item = mems[i];
      if (!item.selected || item.isSaved) continue;
      try {
        await memRepo.upsertMemory(item.toExtracted());
        mems[i] = item.copyWith(isSaved: true);
      } catch (e) {
        errors.add('记忆写入失败：$e');
      }
    }

    unawaited(ref.read(calendarProvider.notifier).refresh());
    unawaited(ref.read(reminderProvider.notifier).refresh());
    unawaited(ref.read(memoryProvider.notifier).loadMemories());

    _updateMessage(
      messageId,
      (msg) => msg.copyWith(
        multiActionBundle: bundle.copyWith(
          calendarEvents: cals,
          reminders: rems,
          memories: mems,
          isExecuting: false,
          feedbackMessage: errors.isEmpty ? null : errors.join('；'),
          clearFeedback: errors.isEmpty,
        ),
      ),
    );
  }

  /// M6c 场景 3：在晨间简报卡内一键顺延过期提醒至明天 09:00。
  Future<void> snoozeBriefReminder(String messageId, String reminderId) async {
    await ref.read(reminderProvider.notifier).snoozeToTomorrow(reminderId);
    _updateMessage(messageId, (msg) {
      final brief = msg.morningBrief;
      if (brief == null) return msg;
      return msg.copyWith(
        morningBrief: brief.copyWith(
          overdueReminders: brief.overdueReminders
              .where((r) => r.reminderId != reminderId)
              .toList(growable: false),
        ),
      );
    });
  }

  /// M6c 场景 3：在晨间简报卡内一键勾选完成提醒。
  Future<void> completeBriefReminder(
    String messageId,
    String reminderId,
  ) async {
    await ref
        .read(reminderProvider.notifier)
        .toggleCompleted(reminderId, completed: true);
    _updateMessage(messageId, (msg) {
      final brief = msg.morningBrief;
      if (brief == null) return msg;
      return msg.copyWith(
        morningBrief: brief.copyWith(
          overdueReminders: brief.overdueReminders
              .where((r) => r.reminderId != reminderId)
              .toList(growable: false),
          pendingReminders: brief.pendingReminders
              .where((r) => r.reminderId != reminderId)
              .toList(growable: false),
        ),
      );
    });
  }

  Future<bool> _tryLocalGbnfIntentExecution({
    required String text,
    required String assistantId,
  }) async {
    if (text.length < 6 || text.endsWith('？') || text.endsWith('?')) {
      return false;
    }
    final settings = ref.read(settingsProvider);
    final activeModel = settings.activeModel;
    if (activeModel == null ||
        activeModel.status != ModelDownloadStatus.ready ||
        activeModel.localPath == null) {
      return false;
    }
    final willRunLocal =
        settings.inferenceMode == InferenceMode.localOnly ||
        const HybridRouter()
                .route(text, localModelReady: true)
                .target ==
            RouteTarget.local;
    if (!willRunLocal) return false;

    try {
      final bridge = ref.read(localLlmBridgeProvider);
      await bridge.loadModel(
        modelPath: activeModel.localPath!,
        nCtx: activeModel.spec.nCtx,
      );
      final extracted = await LocalIntentExtractor(bridge).extract(text);
      if (extracted == null) return false;

      if (extracted.intent == LocalExtractedIntentKind.addReminder &&
          extracted.title.isNotEmpty) {
        final created = await ref.read(reminderProvider.notifier).createReminder(
              ReminderDraft(
                title: extracted.title,
                dueDate: extracted.dueDate,
                notes: text,
              ),
              idempotencyKey:
                  'gbnf-rem-${DateTime.now().microsecondsSinceEpoch}',
            );
        if (created == null) return false;
        final dueStr = extracted.dueDate != null
            ? '${extracted.dueDate!.month}月${extracted.dueDate!.day}日 '
                  '${extracted.dueDate!.hour.toString().padLeft(2, '0')}:'
                  '${extracted.dueDate!.minute.toString().padLeft(2, '0')}'
            : (extracted.timeRaw.isNotEmpty ? extracted.timeRaw : '未设具体时刻');
        _updateMessage(
          assistantId,
          (msg) => msg.copyWith(
            text: '已为你创建系统提醒事项：**${created.title}**（时间：$dueStr）。',
            isStreaming: false,
            source: 'local',
            routeReason: '端侧 GBNF 语法约束意图落地',
            routingAudit: const RoutingAuditRecord(
              target: RouteTarget.local,
              ruleLayer: 'L2-local-gbnf',
              reason: '端侧 GBNF 结构化提取待办并写入系统提醒',
              latencyUs: 0,
              complexityScore: 0.20,
              privacyLocked: true,
            ),
          ),
        );
        return true;
      }

      if (extracted.intent == LocalExtractedIntentKind.addLedger &&
          extracted.amount > 0) {
        final draft = LedgerEntry(
          type: LedgerEntryType.expense,
          amount: extracted.amount,
          merchant: extracted.title.isNotEmpty ? extracted.title : '日常消费',
          category: extracted.category,
          occurredAt: extracted.dueDate ?? DateTime.now(),
          note: text,
          source: LedgerEntrySource.manual,
          createdAt: DateTime.now(),
        );
        await ref.read(ledgerProvider.notifier).saveEntry(draft);
        _updateMessage(
          assistantId,
          (msg) => msg.copyWith(
            text:
                '已记入账本：支出 **¥${draft.amount.toStringAsFixed(2)}**（${draft.merchant} · ${draft.category}）。',
            isStreaming: false,
            source: 'local',
            routeReason: '端侧 GBNF 语法约束意图落地',
            routingAudit: const RoutingAuditRecord(
              target: RouteTarget.local,
              ruleLayer: 'L2-local-gbnf',
              reason: '端侧 GBNF 结构化提取消费并写入本地账本',
              latencyUs: 0,
              complexityScore: 0.20,
              privacyLocked: true,
            ),
          ),
        );
        return true;
      }
    } catch (_) {
      return false;
    }
    return false;
  }

  /// ADR-2A：用户点击对话流里的「存入私人备忘」确认卡片后写入本地 SQLite。
  Future<void> confirmSaveNoteDraft(String messageId) async {
    final target = state.messages.where((m) => m.id == messageId).firstOrNull;
    final draft = target?.noteDraft;
    if (draft == null || draft.isSaved) return;
    await ref.read(notesProvider.notifier).addNote(
      content: draft.content,
      tags: draft.tags,
    );
    _updateMessage(
      messageId,
      (msg) => msg.copyWith(noteDraft: draft.copyWith(isSaved: true)),
    );
  }

  void _handleTransportFailure(
    String assistantId, {
    required String errorMessage,
    required String originalPrompt,
  }) {
    _updateMessage(
      assistantId,
      (msg) => msg.copyWith(
        isStreaming: false,
        errorMessage: errorMessage,
      ),
    );
    state = state.copyWith(
      connectionState: ChatConnectionState.disconnected,
      errorMessage: errorMessage,
      retryMessage: originalPrompt,
    );
    unawaited(_cleanupStream());
  }

  void _updateMessage(
    String messageId,
    ChatMessage Function(ChatMessage) transform,
  ) {
    final updated = [
      for (final msg in state.messages)
        if (msg.id == messageId) transform(msg) else msg,
    ];
    state = state.copyWith(messages: updated);
  }
}

final chatProvider = NotifierProvider<ChatNotifier, ChatState>(
  ChatNotifier.new,
);
