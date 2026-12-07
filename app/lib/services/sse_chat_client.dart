import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import '../models/chat_event.dart';
import 'chat_engine.dart';

class _HttpStatusException extends http.ClientException {
  _HttpStatusException(this.statusCode, super.message, [super.uri]);

  final int statusCode;

  bool get isClientError => statusCode >= 400 && statusCode < 500;
}

/// M1 核心难点：将 HTTP 原始字节流 (`Stream<List<int>>`) 解析为强类型 [SseEvent] 流。
class SseFrameParser {
  const SseFrameParser._();

  /// 将原始字节流转换为结构化 [SseEvent] 流（处理中文 UTF-8 跨 chunk 与粘包/半包）。
  static Stream<SseEvent> parse(Stream<List<int>> byteStream) async* {
    final lines = byteStream
        .transform(utf8.decoder)
        .transform(const LineSplitter());

    var currentId = '';
    var currentEvent = '';
    final dataLines = <String>[];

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

    await for (final line in lines) {
      if (line.isEmpty) {
        final parsed = flushFrame();
        if (parsed != null) yield parsed;
      } else if (line.startsWith(':')) {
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

    final trailing = flushFrame();
    if (trailing != null) yield trailing;
  }
}

/// M1/M3 云端 SSE 引擎实现：
/// - 对接 `POST /api/v1/chat`（带 15s 响应头连接超时防黑洞网络卡死）；
/// - 弱网断流自动携带 `Last-Event-ID` 续传 `GET /api/v1/runs/{run_id}/events`（遇 404/4xx 立即止损不空转）；
/// - 点击【停止】0ms 立即关闭本地连接并打断退避，同时异步通知后端 `POST /runs/{run_id}/cancel`。
class SseChatClient implements ResumableChatEngine {
  SseChatClient({
    String? baseUrl,
    http.Client Function()? clientFactory,
    this.maxResumeAttempts = 2,
    this.resumeBackoff = const Duration(milliseconds: 350),
    this.connectTimeout = const Duration(seconds: 15),
  }) : _baseUrl = baseUrl ?? AppConfig.apiBaseUrl,
       _clientFactory = clientFactory ?? http.Client.new;

  final String _baseUrl;
  final http.Client Function() _clientFactory;
  final int maxResumeAttempts;
  final Duration resumeBackoff;
  final Duration connectTimeout;

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    return _openSseSession(
      initialUri: Uri.parse('$_baseUrl/api/v1/chat'),
      initialBody: {
        'user_id': userId,
        'thread_id': threadId,
        'message': message,
        if (memoryContext.isNotEmpty) 'memory_context': memoryContext,
      },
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
    return _openSseSession(
      initialUri: Uri.parse('$_baseUrl/api/v1/runs/$runId/resume'),
      initialBody: {
        'thread_id': threadId,
        'action_id': actionId,
        'idempotency_key': idempotencyKey,
        'approved': approved,
        'status': status,
        'result': result,
      },
      presetRunId: runId,
    );
  }

  ChatStreamHandle _openSseSession({
    required Uri initialUri,
    required Map<String, Object?> initialBody,
    String? presetRunId,
  }) {
    http.Client? activeClient;
    final controller = StreamController<SseEvent>();
    final cancelCompleter = Completer<void>();
    var isCancelled = false;
    String? activeRunId = presetRunId;
    var lastEventId = 0;

    Future<void> notifyServerCancel(String runId) async {
      final cancelClient = _clientFactory();
      try {
        await cancelClient
            .post(Uri.parse('$_baseUrl/api/v1/runs/$runId/cancel'))
            .timeout(const Duration(seconds: 2));
      } catch (_) {
        // 取消通知失败不影响本地立即止损
      } finally {
        cancelClient.close();
      }
    }

    Future<void> cancel() async {
      if (isCancelled) return;
      isCancelled = true;
      if (!cancelCompleter.isCompleted) {
        cancelCompleter.complete();
      }
      activeClient?.close();
      activeClient = null;
      if (!controller.isClosed) {
        await controller.close();
      }
      // 异步 fire-and-forget 通知后端止损，绝不让点击【停止】阻塞 UI 2 秒
      final rid = activeRunId;
      if (rid != null && rid.isNotEmpty) {
        unawaited(notifyServerCancel(rid));
      }
    }

    Future<({bool terminal, int emittedCount})> consumeStream(http.Request request) async {
      final client = _clientFactory();
      activeClient = client;
      var reachedTerminal = false;
      var emitted = 0;
      try {
        final response = await client.send(request).timeout(connectTimeout);
        if (response.statusCode != 200) {
          final body = await response.stream.bytesToString();
          throw _HttpStatusException(
            response.statusCode,
            response.statusCode == 404
                ? '续传会话已过期（404），请点击重试重新生成。'
                : '服务端返回异常状态码 ${response.statusCode}${body.isNotEmpty ? ': $body' : ''}',
            request.url,
          );
        }

        await for (final event in SseFrameParser.parse(response.stream)) {
          if (isCancelled || controller.isClosed) {
            return (terminal: true, emittedCount: emitted);
          }
          if (event.runId.isNotEmpty) {
            activeRunId = event.runId;
          }
          if (event.eventId > 0) {
            if (event.eventId <= lastEventId) {
              continue;
            }
            lastEventId = event.eventId;
          }
          emitted += 1;
          controller.add(event);
          if (event is DoneEvent ||
              event is ErrorEvent ||
              event is ActionRequiredEvent) {
            reachedTerminal = true;
          }
        }
        return (terminal: reachedTerminal, emittedCount: emitted);
      } finally {
        client.close();
        if (identical(activeClient, client)) {
          activeClient = null;
        }
      }
    }

    Future<void> run() async {
      try {
        final initialReq = http.Request('POST', initialUri)
          ..headers['Content-Type'] = 'application/json'
          ..headers['Accept'] = 'text/event-stream'
          ..body = jsonEncode(initialBody);

        var done = false;
        Object? lastError;
        StackTrace? lastStack;

        try {
          final result = await consumeStream(initialReq);
          done = result.terminal;
        } catch (err, st) {
          lastError = err;
          lastStack = st;
        }

        // 初始请求如果是 4xx 客户端错误，直接失败不进续传
        final initialClientErr = lastError is _HttpStatusException && lastError.isClientError;

        var attempt = 0;
        while (!done &&
            !initialClientErr &&
            !isCancelled &&
            !controller.isClosed &&
            activeRunId != null &&
            attempt < maxResumeAttempts) {
          attempt += 1;
          // 退避等待可被 cancel() 立即打断
          await Future.any<void>([
            Future<void>.delayed(resumeBackoff * attempt),
            cancelCompleter.future,
          ]);
          if (isCancelled || controller.isClosed) break;

          final resumeReq = http.Request(
            'GET',
            Uri.parse('$_baseUrl/api/v1/runs/$activeRunId/events'),
          )
            ..headers['Accept'] = 'text/event-stream'
            ..headers['Last-Event-ID'] = '$lastEventId';

          try {
            lastError = null;
            lastStack = null;
            final result = await consumeStream(resumeReq);
            done = result.terminal;
            // 服务端 200 正常关流但未产出任何新帧（例如服务端已被取消），不再空转重试
            if (!done && result.emittedCount == 0) {
              break;
            }
          } on _HttpStatusException catch (err, st) {
            lastError = err;
            lastStack = st;
            if (err.isClientError) {
              // 404/422 立即快速失败，绝不白等重试
              break;
            }
          } catch (err, st) {
            lastError = err;
            lastStack = st;
          }
        }

        if (!done && lastError != null && !isCancelled && !controller.isClosed) {
          controller.addError(lastError, lastStack);
        }
      } finally {
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    }

    unawaited(run());
    return ChatStreamHandle(stream: controller.stream, cancel: cancel);
  }
}
