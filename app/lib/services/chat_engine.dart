import '../models/chat_event.dart';

/// 一次流式对话的句柄：对外暴露事件流与立即取消回调。
class ChatStreamHandle {
  const ChatStreamHandle({
    required this.stream,
    required this.cancel,
  });

  final Stream<SseEvent> stream;

  /// 立即终止本次推理/网络流（点击【停止】或页面销毁时调用）。
  final Future<void> Function() cancel;
}

/// 跨端统一推理引擎抽象（≈ Swift protocol）。
/// - M1: [SseChatClient]（云端 FastAPI SSE）
/// - M2: LocalLlmChatEngine（端侧 llama.cpp / Apple Foundation Models EventChannel）
/// - M3: HybridRouterEngine（端云路由器，内部代理上述两者）
/// Riverpod 状态机与 UI 层只依赖本接口，后续扩展端侧与路由无需改 UI。
abstract interface class ChatEngine {
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
  });
}
