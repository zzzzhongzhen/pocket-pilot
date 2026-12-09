import '../models/chat_event.dart';
import '../models/routing_audit.dart';
import 'hybrid_router.dart';
import 'local_prompt_builder.dart';

export 'local_prompt_builder.dart' show ChatHistoryTurn;

/// 一次流式对话的句柄：对外暴露事件流、立即取消回调及路由/RAG 透明元信息。
class ChatStreamHandle {
  const ChatStreamHandle({
    required this.stream,
    required this.cancel,
    this.routeDecision,
    this.recalledMemoriesFuture,
    this.routingAuditFuture,
  });

  final Stream<SseEvent> stream;

  /// 立即终止本次推理/网络流（点击【停止】或页面销毁时调用）。
  final Future<void> Function() cancel;

  /// M3：本次对话的端云路由决策结果（用于气泡底部展示透明来源徽章与原因）。
  final RouteDecision? routeDecision;

  /// M3：本次对话前本地离线 RAG 异步召回的相关记忆/备忘摘要。
  final Future<List<String>>? recalledMemoriesFuture;

  /// M8a：本次对话的端云路由与隐私拦截审计快照（供气泡顶部徽章与透视镜展示）。
  final Future<RoutingAuditRecord>? routingAuditFuture;
}

/// 跨端统一推理引擎抽象（≈ Swift protocol）。
/// - M1: [SseChatClient]（云端 FastAPI SSE + M3 Last-Event-ID 弱网续传）
/// - M2: [LocalLlmChatEngine]（端侧 llama.cpp 原生桥接）
/// - M3: [HybridRouterEngine]（两级混合路由 + 本地离线 RAG 注入）
abstract interface class ChatEngine {
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  });
}

/// M5a 增量扩展：支持透传最近多轮对话历史给端侧离线引擎（云端通过 thread_id Checkpointer 维护）。
abstract interface class ContextualChatEngine implements ChatEngine {
  ChatStreamHandle sendMessageWithHistory({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
    List<ChatHistoryTurn> history = const [],
  });
}

/// M4 增量扩展：支持恢复被服务端 LangGraph `interrupt()` 挂起的会话流。
/// 由 [SseChatClient] 与 [HybridRouterEngine] 实现，[LocalLlmChatEngine] 零改动。
abstract interface class ResumableChatEngine implements ChatEngine {
  ChatStreamHandle resumeAction({
    required String runId,
    required String threadId,
    required String actionId,
    required String idempotencyKey,
    required bool approved,
    required String status,
    required Map<String, Object?> result,
  });
}
