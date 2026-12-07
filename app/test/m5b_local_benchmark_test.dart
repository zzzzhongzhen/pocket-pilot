import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_pilot/models/chat_event.dart';
import 'package:pocket_pilot/services/chat_engine.dart';
import 'package:pocket_pilot/services/local_quality_benchmark.dart';

class _BenchmarkFakeEngine implements ContextualChatEngine {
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
    final reply = switch (message) {
      final m when m.contains('记一下') =>
        '好的，已帮你记录。\n```json\n{"action":"save_note","content":"社保卡在书房第二个抽屉","tags":["证件"]}\n```',
      final m when m.contains('周几') => '根据本地记忆，你平时周二和周四晚上固定健身。',
      final m when m.contains('刚才') => '你刚才提到的是明天下午去南山科技园开会。',
      final m when m.contains('今天安排') => '目前本地未查到你今天的日程安排，你可以告诉我需要新建哪些日程。',
      final m when m.contains('穿什么') => '深圳下雨降温时建议带把折叠伞并穿件薄外套。',
      _ => '收到，我会简洁帮你跟进这件事。',
    };

    return ChatStreamHandle(
      stream: Stream<SseEvent>.fromIterable([
        DeltaEvent(eventId: 1, runId: 'bench_1', text: reply),
        const DoneEvent(
          eventId: 2,
          runId: 'bench_1',
          source: 'local',
          latencyMs: 900,
          promptTokens: 80,
          completionTokens: 28,
          ttftMs: 220,
          tokensPerSecond: 31.5,
        ),
      ]),
      cancel: () async {},
    );
  }
}

void main() {
  test('M5b 端侧质量自检运行 6 题并导出标准评测 JSON', () async {
    final runner = LocalQualityBenchmarkRunner(engine: _BenchmarkFakeEngine());
    final progressSteps = <int>[];

    final report = await runner.run(
      runLabel: 'qwen2.5-1.5b-m5a-test',
      onProgress: (completed, total) => progressSteps.add(completed),
    );

    expect(report.samples.length, LocalQualityBenchmarkRunner.cases.length);
    expect(report.samples.length, 6);
    expect(progressSteps.last, 6);
    expect(report.avgTtftMs, closeTo(220, 1));
    expect(report.avgTokensPerSecond, closeTo(31.5, 0.1));
    expect(report.garbledCount, 0);
    expect(report.degenerateCount, 0);
    expect(report.passCount, 6);

    final exported = jsonDecode(report.toExportJson()) as Map<String, dynamic>;
    expect(exported['run_label'], 'qwen2.5-1.5b-m5a-test');
    final samples = exported['samples'] as List<dynamic>;
    expect(samples.length, 6);
    expect((samples.first as Map<String, dynamic>)['id'], isNotEmpty);
    expect((samples.first as Map<String, dynamic>)['tokens_per_second'], 31.5);
  });
}
