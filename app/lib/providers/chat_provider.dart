import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_config.dart';
import '../models/chat_event.dart';
import '../models/chat_message.dart';
import '../models/local_model_info.dart';
import '../models/private_note.dart';
import '../services/chat_engine.dart';
import '../services/hybrid_router.dart';
import '../services/hybrid_router_engine.dart';
import '../services/local_llm_chat_engine.dart';
import '../services/sse_chat_client.dart';
import 'memory_provider.dart';
import 'notes_provider.dart';
import 'settings_provider.dart';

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
