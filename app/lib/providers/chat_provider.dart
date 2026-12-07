import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_config.dart';
import '../models/calendar_event.dart';
import '../models/chat_event.dart';
import '../models/chat_message.dart';
import '../models/local_model_info.dart';
import '../models/private_note.dart';
import '../services/brief_weather_client.dart';
import '../services/chat_engine.dart';
import '../services/client_action_coordinator.dart';
import '../services/hybrid_router.dart';
import '../services/hybrid_router_engine.dart';
import '../services/local_llm_chat_engine.dart';
import '../services/morning_brief_analyzer.dart';
import '../services/ocr_repository.dart';
import '../services/ocr_schedule_parser.dart';
import '../services/sse_chat_client.dart';
import '../storage/local_memory_store.dart';
import 'calendar_provider.dart';
import 'memory_provider.dart';
import 'notes_provider.dart';
import 'settings_provider.dart';

final briefWeatherClientProvider = Provider<BriefWeatherClient>(
  (ref) => HttpBriefWeatherClient(),
);

final ocrRepositoryProvider = Provider<OcrRepository>(
  (ref) => MethodChannelOcrRepository(),
);

final clientActionIdempotencyStoreProvider =
    Provider<ClientActionIdempotencyStore>(
      (ref) => SqfliteClientActionIdempotencyStore(),
    );

final clientActionCoordinatorProvider = Provider<ClientActionCoordinator>(
  (ref) => ClientActionCoordinator(
    calendarRepository: ref.watch(calendarRepositoryProvider),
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
    return localEngine;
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

      final engine = ref.read(chatEngineProvider);
      final handle = engine.sendMessage(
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
        _updateMessage(
          assistantId,
          (msg) => msg.copyWith(routeReason: handle.routeDecision!.reason),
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

      case DoneEvent(:final source, :final latencyMs):
        _updateMessage(assistantId, (msg) {
          final draft = NoteDraft.tryExtractFromText(msg.text);
          return msg.copyWith(
            source: source,
            latencyMs: latencyMs,
            isStreaming: false,
            noteDraft: draft,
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

  /// M4c：用户在审批卡上点击【确认执行】或【取消操作】（带幂等防连点守卫）。
  Future<void> resolvePendingApproval(
    String messageId, {
    required bool approved,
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
    );

    _updateMessage(
      messageId,
      (msg) => msg.copyWith(
        pendingApproval: approval.copyWith(
          decision: approved
              ? ApprovalDecisionStatus.approved
              : ApprovalDecisionStatus.cancelled,
        ),
      ),
    );

    if (approved && outcome.status == 'ok') {
      unawaited(ref.read(calendarProvider.notifier).refresh());
    }

    await _resumeCloudStream(
      assistantId: messageId,
      event: approval.event,
      outcome: outcome,
      originalPrompt: approval.originalPrompt,
    );
  }

  /// M4e：一键生成今日晨间简报（确定性撞车 + 带伞规则；无日程严禁编造；离线优雅降级）。
  Future<void> generateMorningBrief({String city = '深圳'}) async {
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

    final weather = await ref
        .read(briefWeatherClientProvider)
        .fetchDailyWeather(city: city);

    final report = MorningBriefAnalyzer.analyze(
      date: dayStart,
      events: todayEvents,
      weather: weather,
      pendingNotesCount: pendingNotesCount,
      calendarGranted: calendarGranted,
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

  /// M4d：100% 离线截图 OCR 识别并弹出可编辑确认卡（严禁触发任何网络请求）。
  Future<void> importScreenshotForOcr() async {
    if (state.isBusy || _isSending) return;
    final sw = Stopwatch()..start();
    try {
      final ocr = await ref.read(ocrRepositoryProvider).pickAndRecognizeText();
      sw.stop();
      if (ocr.cancelled) return;

      final draft = OcrScheduleParser.parse(
        ocr.text,
        confidence: ocr.confidence,
      );
      final assistantId = _nextMessageId('assistant');
      final msg = ChatMessage(
        id: assistantId,
        role: ChatRole.assistant,
        text: '',
        source: 'local',
        latencyMs: sw.elapsedMilliseconds,
        routeReason: '离线 Vision OCR · 原图不出端',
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

  Future<void> saveScreenshotDraftToCalendar(String messageId) async {
    final target = state.messages.where((m) => m.id == messageId).firstOrNull;
    final draft = target?.screenshotDraft;
    if (draft == null || draft.isCalendarSaved) return;
    final created = await ref.read(calendarProvider.notifier).createEvent(
      draft.toCalendarDraft(),
      idempotencyKey: 'ocr_cal_$messageId',
    );
    if (created != null) {
      _updateMessage(
        messageId,
        (msg) => msg.copyWith(
          screenshotDraft: draft.copyWith(isCalendarSaved: true),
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
