import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import '../models/chat_event.dart';
import 'chat_engine.dart';

/// M1 核心难点：将 HTTP 原始字节流 (`Stream<List<int>>`) 解析为强类型 [SseEvent] 流。
///
/// 为什么不能把每个 chunk 直接 `utf8.decode(chunk)` 后 `split('\n\n')`？
/// 1. TCP 随时会把一个 3 字节中文 UTF-8 字符从中间劈开分到两个 chunk，直接 decode 会乱码抛异常；
/// 2. TCP 粘包/半包会导致一个 chunk 里包含 1.5 帧或 0.3 帧，必须按行缓冲，遇到空行才提交一帧。
class SseFrameParser {
  const SseFrameParser._();

  /// 将原始字节流转换为结构化 [SseEvent] 流。
  static Stream<SseEvent> parse(Stream<List<int>> byteStream) async* {
    // ① 流式解码管线：utf8.decoder 内部会缓存被劈开的半个中文字节，
    //    LineSplitter 内部会缓存半行，并兼容 \n / \r\n。
    final lines = byteStream
        .transform(utf8.decoder)
        .transform(const LineSplitter());

    // ② 当前帧的缓冲区（一帧 = 若干行 + 一个空行）
    var currentId = '';
    var currentEvent = '';
    final dataLines = <String>[];

    // 把缓冲区里攒好的一帧转成事件，并清空缓冲区
    SseEvent? flushFrame() {
      SseEvent? parsed;
      if (currentEvent.isNotEmpty && dataLines.isNotEmpty) {
        parsed = SseEvent.fromFrame(
          id: currentId,
          event: currentEvent,
          data: dataLines.join('\n'),
        );
      }
      currentId = '';
      currentEvent = '';
      dataLines.clear();
      return parsed;
    }

    // ③ 逐行处理
    await for (final line in lines) {
      if (line.isEmpty) {
        // 空行 = 一帧结束
        final parsed = flushFrame();
        if (parsed != null) yield parsed;
      } else if (line.startsWith(':')) {
        // 心跳 / 注释行，忽略
        continue;
      } else if (line.startsWith('id:')) {
        currentId = line.substring(3).trim();
      } else if (line.startsWith('event:')) {
        currentEvent = line.substring(6).trim();
      } else if (line.startsWith('data:')) {
        var value = line.substring(5);
        if (value.startsWith(' ')) value = value.substring(1);
        dataLines.add(value);
      }
    }

    // ④ 流结束但最后一帧没跟空行时，补交最后一帧
    final trailing = flushFrame();
    if (trailing != null) yield trailing;
  }
}

/// M1 云端 SSE 引擎实现：对接后端 `POST /api/v1/chat`。
class SseChatClient implements ChatEngine {
  SseChatClient({
    String? baseUrl,
    http.Client Function()? clientFactory,
  }) : _baseUrl = baseUrl ?? AppConfig.apiBaseUrl,
       _clientFactory = clientFactory ?? http.Client.new;

  final String _baseUrl;
  final http.Client Function() _clientFactory;

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
  }) {
    final client = _clientFactory();
    final controller = StreamController<SseEvent>();
    var isCancelled = false;

    Future<void> cancel() async {
      if (isCancelled) return;
      isCancelled = true;
      // 直接关闭底层 HTTP 连接，促使后端触发 is_disconnected() / CancelledError 止损
      client.close();
      if (!controller.isClosed) {
        await controller.close();
      }
    }

    Future<void> run() async {
      try {
        final uri = Uri.parse('$_baseUrl/api/v1/chat');
        final request = http.Request('POST', uri)
          ..headers['Content-Type'] = 'application/json'
          ..headers['Accept'] = 'text/event-stream'
          ..body = jsonEncode({
            'user_id': userId,
            'thread_id': threadId,
            'message': message,
          });

        final response = await client.send(request);
        if (response.statusCode != 200) {
          final body = await response.stream.bytesToString();
          if (!isCancelled && !controller.isClosed) {
            controller.addError(
              http.ClientException(
                '服务端返回异常状态码 ${response.statusCode}${body.isNotEmpty ? ': $body' : ''}',
                uri,
              ),
            );
          }
          return;
        }

        await for (final event in SseFrameParser.parse(response.stream)) {
          if (isCancelled || controller.isClosed) {
            break;
          }
          controller.add(event);
        }
      } catch (error, stackTrace) {
        if (!isCancelled && !controller.isClosed) {
          controller.addError(error, stackTrace);
        }
      } finally {
        client.close();
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    }

    unawaited(run());
    return ChatStreamHandle(stream: controller.stream, cancel: cancel);
  }
}
