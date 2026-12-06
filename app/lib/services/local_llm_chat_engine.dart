import 'dart:async';

import '../models/chat_event.dart';
import '../models/local_model_info.dart';
import 'chat_engine.dart';
import 'local_llm_bridge.dart';

/// M2 端侧离线推理引擎：实现与云端完全一致的 [ChatEngine] 接口，
/// 让 [ChatNotifier] 与 [HomeChatPage] 零重构切换端/云推理。
class LocalLlmChatEngine implements ChatEngine {
  LocalLlmChatEngine({
    required this.bridge,
    required this.activeModelResolver,
  });

  final LocalLlmBridge bridge;
  final LocalModelRecord? Function() activeModelResolver;
  int _runSeq = 0;

  static const String _localSystemPrompt = '''
你是 PocketPilot 的端侧离线私人管家，回答简洁清晰。
如果用户明确让你“记下/记录/备忘”某件私人信息（如证件位置、密码提示、个人事项），
请在简短确认回复后，附带如下 JSON 代码块以便 App 弹出保存卡片：
```json
{"action": "save_note", "content": "要记住的具体内容", "tags": ["可选标签"]}
```
非记录类问题不要输出该 JSON。
''';

  String _buildChatMlPrompt(String userMessage, List<String> memoryContext) {
    final memoryBlock = memoryContext.isEmpty
        ? ''
        : '\n以下是从用户手机本地检索到的相关备忘与个人记忆（仅本地可见）：\n'
              '${memoryContext.map((m) => '- $m').join('\n')}\n';
    return '<|im_start|>system\n$_localSystemPrompt$memoryBlock<|im_end|>\n'
        '<|im_start|>user\n$userMessage<|im_end|>\n'
        '<|im_start|>assistant\n';
  }

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    _runSeq += 1;
    final runId = 'local_${DateTime.now().millisecondsSinceEpoch}_$_runSeq';
    final controller = StreamController<SseEvent>();
    Completer<void>? activeCompleter;
    StreamSubscription<NativeLlmEvent>? sub;
    var eventId = 0;
    var isCancelled = false;

    int nextId() {
      eventId += 1;
      return eventId;
    }

    Future<void> cancel() async {
      if (isCancelled) return;
      isCancelled = true;
      await sub?.cancel();
      sub = null;
      if (activeCompleter != null && !activeCompleter!.isCompleted) {
        activeCompleter!.complete();
      }
      await bridge.stopGeneration(runId: runId);
      if (!controller.isClosed) {
        await controller.close();
      }
    }

    Future<void> run() async {
      final activeModel = activeModelResolver();
      final modelPath = activeModel?.localPath;
      // ADR-1A：未下载离线模型时绝不静默回退云端，发射 MODEL_NOT_DOWNLOADED 引导下载
      if (activeModel == null ||
          activeModel.status != ModelDownloadStatus.ready ||
          modelPath == null ||
          modelPath.isEmpty) {
        if (!controller.isClosed) {
          controller.add(
            ErrorEvent(
              eventId: nextId(),
              runId: runId,
              code: 'MODEL_NOT_DOWNLOADED',
              message: '当前请求需在手机本地离线处理，尚未下载离线模型。请前往设置页下载后再使用（已阻止回退云端）。',
            ),
          );
          await controller.close();
        }
        return;
      }

      try {
        if (!controller.isClosed) {
          controller.add(
            StatusEvent(eventId: nextId(), runId: runId, stage: 'thinking'),
          );
        }

        await bridge.loadModel(
          modelPath: modelPath,
          nCtx: activeModel.spec.nCtx,
        );
        if (isCancelled) return;

        final completer = Completer<void>();
        activeCompleter = completer;
        sub = bridge.events.listen(
          (nativeEvent) {
            if (isCancelled || controller.isClosed) return;
            if (nativeEvent.type == 'memory_warning') {
              controller.add(
                ErrorEvent(
                  eventId: nextId(),
                  runId: runId,
                  code: 'OOM',
                  message: nativeEvent.message ?? '系统内存紧张，已自动卸载本地模型以防闪退。',
                ),
              );
              if (!completer.isCompleted) completer.complete();
              return;
            }
            if (nativeEvent.runId.isNotEmpty && nativeEvent.runId != runId) {
              return;
            }

            switch (nativeEvent.type) {
              case 'status':
                controller.add(
                  StatusEvent(
                    eventId: nextId(),
                    runId: runId,
                    stage: nativeEvent.stage ?? 'thinking',
                  ),
                );
              case 'token':
                final text = nativeEvent.text ?? '';
                if (text.isNotEmpty) {
                  controller.add(
                    DeltaEvent(eventId: nextId(), runId: runId, text: text),
                  );
                }
              case 'done':
                controller.add(
                  DoneEvent(
                    eventId: nextId(),
                    runId: runId,
                    source: 'local',
                    latencyMs: nativeEvent.latencyMs ?? 0,
                    promptTokens: 0,
                    completionTokens: nativeEvent.completionTokens ?? 0,
                  ),
                );
                if (!completer.isCompleted) completer.complete();
              case 'error':
                controller.add(
                  ErrorEvent(
                    eventId: nextId(),
                    runId: runId,
                    code: nativeEvent.code ?? 'INTERNAL',
                    message: nativeEvent.message ?? '本地模型推理失败。',
                  ),
                );
                if (!completer.isCompleted) completer.complete();
            }
          },
          onError: (Object error) {
            if (!isCancelled && !controller.isClosed) {
              controller.add(
                ErrorEvent(
                  eventId: nextId(),
                  runId: runId,
                  code: 'INTERNAL',
                  message: '本地推理通道异常：$error',
                ),
              );
            }
            if (!completer.isCompleted) completer.complete();
          },
        );

        await bridge.startGeneration(
          runId: runId,
          prompt: _buildChatMlPrompt(message, memoryContext),
        );
        await completer.future;
      } on LocalLlmException catch (e) {
        if (!isCancelled && !controller.isClosed) {
          controller.add(
            ErrorEvent(
              eventId: nextId(),
              runId: runId,
              code: e.code,
              message: e.message,
            ),
          );
        }
      } catch (e) {
        if (!isCancelled && !controller.isClosed) {
          controller.add(
            ErrorEvent(
              eventId: nextId(),
              runId: runId,
              code: 'INTERNAL',
              message: '本地推理异常：$e',
            ),
          );
        }
      } finally {
        await sub?.cancel();
        sub = null;
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    }

    unawaited(run());
    return ChatStreamHandle(stream: controller.stream, cancel: cancel);
  }
}
