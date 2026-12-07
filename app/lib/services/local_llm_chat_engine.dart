import 'dart:async';

import '../models/chat_event.dart';
import '../models/local_model_info.dart';
import 'chat_engine.dart';
import 'local_llm_bridge.dart';
import 'local_prompt_builder.dart';

/// M2/M5a 端侧离线推理引擎：实现与云端完全一致的 [ChatEngine] 接口，
/// 并通过 [ContextualChatEngine] 注入多轮历史、本地时间与优化采样链。
class LocalLlmChatEngine implements ContextualChatEngine {
  LocalLlmChatEngine({
    required this.bridge,
    required this.activeModelResolver,
    this.nowProvider,
  });

  final LocalLlmBridge bridge;
  final LocalModelRecord? Function() activeModelResolver;
  final DateTime Function()? nowProvider;
  int _runSeq = 0;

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
            StatusEvent(
              eventId: nextId(),
              runId: runId,
              stage: 'loading_model',
            ),
          );
        }

        await bridge.loadModel(
          modelPath: modelPath,
          nCtx: activeModel.spec.nCtx,
        );
        if (isCancelled) return;
        if (!controller.isClosed) {
          controller.add(
            StatusEvent(eventId: nextId(), runId: runId, stage: 'thinking'),
          );
        }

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
                    ttftMs: nativeEvent.ttftMs,
                    tokensPerSecond: nativeEvent.tokensPerSecond,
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

        final prompt = LocalPromptBuilder.buildChatMlPrompt(
          userMessage: message,
          memoryContext: memoryContext,
          history: history,
          now: nowProvider?.call(),
        );
        await bridge.startGeneration(
          runId: runId,
          prompt: prompt,
          maxTokens: 512,
          temperature: 0.45,
          topP: 0.90,
          topK: 40,
          minP: 0.05,
          repeatPenalty: 1.12,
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
