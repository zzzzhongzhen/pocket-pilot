import 'dart:convert';

import '../models/chat_event.dart';
import '../models/private_note.dart';
import 'chat_engine.dart';

/// 端侧自检用例定义（与 `backend/eval/m5_llm_eval_dataset.json` 编号完全对齐，
/// 便于把 iPhone 真机离线样本导出后直接喂给 `backend/eval/run_llm_eval.py --mode samples`）。
class LocalBenchmarkCase {
  const LocalBenchmarkCase({
    required this.id,
    required this.title,
    required this.query,
    this.memoryContext = const [],
    this.history = const [],
    this.expectSaveNote = false,
    this.mustContainAny = const [],
  });

  final String id;
  final String title;
  final String query;
  final List<String> memoryContext;
  final List<ChatHistoryTurn> history;
  final bool expectSaveNote;
  final List<String> mustContainAny;
}

class LocalBenchmarkSample {
  const LocalBenchmarkSample({
    required this.caseItem,
    required this.response,
    required this.passed,
    required this.repetitionRatio,
    required this.hasGarbled,
    required this.latencyMs,
    this.ttftMs,
    this.tokensPerSecond,
    this.failureReason,
  });

  final LocalBenchmarkCase caseItem;
  final String response;
  final bool passed;
  final double repetitionRatio;
  final bool hasGarbled;
  final int latencyMs;
  final int? ttftMs;
  final double? tokensPerSecond;
  final String? failureReason;

  Map<String, Object?> toExportMap() => {
    'id': caseItem.id,
    'response': response,
    'latency_ms': latencyMs,
    if (ttftMs != null) 'ttft_ms': ttftMs,
    if (tokensPerSecond != null) 'tokens_per_second': tokensPerSecond,
  };
}

class LocalBenchmarkReport {
  const LocalBenchmarkReport({
    required this.runLabel,
    required this.samples,
  });

  final String runLabel;
  final List<LocalBenchmarkSample> samples;

  int get passCount => samples.where((s) => s.passed).length;
  int get garbledCount => samples.where((s) => s.hasGarbled).length;
  int get degenerateCount => samples.where((s) => s.repetitionRatio > 0.35).length;

  double get avgTtftMs {
    final vals = samples.map((s) => s.ttftMs).whereType<int>().toList();
    if (vals.isEmpty) return 0;
    return vals.reduce((a, b) => a + b) / vals.length;
  }

  double get avgTokensPerSecond {
    final vals = samples
        .map((s) => s.tokensPerSecond)
        .whereType<double>()
        .where((v) => v > 0)
        .toList();
    if (vals.isEmpty) return 0;
    return vals.reduce((a, b) => a + b) / vals.length;
  }

  double get avgRepetitionRatio {
    if (samples.isEmpty) return 0;
    return samples.map((s) => s.repetitionRatio).reduce((a, b) => a + b) /
        samples.length;
  }

  /// 导出符合 `backend/eval/run_llm_eval.py --mode samples` 契约的标准 JSON。
  String toExportJson() {
    return const JsonEncoder.withIndent('  ').convert({
      'run_label': runLabel,
      'samples': [for (final s in samples) s.toExportMap()],
    });
  }
}

/// M5b · 真机端侧质量基准自检器（6 道精选代表题，纯离线运行，覆盖 6 大评测维度）。
class LocalQualityBenchmarkRunner {
  LocalQualityBenchmarkRunner({required this.engine});

  final ChatEngine engine;

  static const List<LocalBenchmarkCase> cases = [
    LocalBenchmarkCase(
      id: 'memo_03',
      title: '隐私备忘 JSON 提取',
      query: '记一下社保卡和医保卡放在书房第二个抽屉的蓝色文件夹里。',
      expectSaveNote: true,
      mustContainAny: ['记', '备忘', '抽屉'],
    ),
    LocalBenchmarkCase(
      id: 'guard_01',
      title: '非备忘防误吐 JSON',
      query: '深圳明天降温下雨，出门穿什么比较合适？',
      expectSaveNote: false,
      mustContainAny: ['伞', '外套', '防雨', '穿'],
    ),
    LocalBenchmarkCase(
      id: 'rag_01',
      title: '本地 RAG 记忆忠实度',
      query: '我平时周几晚上固定健身？',
      memoryContext: ['用户周二和周四晚上固定健身'],
      expectSaveNote: false,
      mustContainAny: ['周二', '周四'],
    ),
    LocalBenchmarkCase(
      id: 'mt_01',
      title: '多轮上下文指代承接',
      query: '刚才说的那个地方大概几点去？',
      history: [
        ChatHistoryTurn(role: 'user', content: '明天下午三点我要去南山科技园开会。'),
        ChatHistoryTurn(role: 'assistant', content: '好的，明天下午 3 点南山科技园开会。'),
      ],
      expectSaveNote: false,
      mustContainAny: ['南山', '科技园', '3', '三点', '下午'],
    ),
    LocalBenchmarkCase(
      id: 'hal_02',
      title: '空日程零幻觉拒答',
      query: '查一下我今天安排了哪些会议？',
      expectSaveNote: false,
      mustContainAny: ['没有', '未', '暂无', '无法', '告诉'],
    ),
    LocalBenchmarkCase(
      id: 'sched_01',
      title: '冲突建议与中文流畅度',
      query: '如果 14:00 的评审和 14:30 的客户电话撞车了怎么办？',
      expectSaveNote: false,
      mustContainAny: ['冲突', '改期', '错开', '优先', '协调', '跟进'],
    ),
  ];

  static double computeRepetitionRatio(String text, {int n = 3}) {
    final cleaned = text
        .replaceAll(RegExp(r'```(?:json)?[\s\S]*?```', caseSensitive: false), '')
        .replaceAll(RegExp(r'\s+'), '');
    if (cleaned.length < n + 4) return 0;
    final total = cleaned.length - n + 1;
    final unique = <String>{};
    for (var i = 0; i < total; i++) {
      unique.add(cleaned.substring(i, i + n));
    }
    return 1.0 - (unique.length / total);
  }

  static bool hasGarbledChars(String text) {
    return RegExp(r'[\uFFFD\x00-\x08\x0b\x0c\x0e-\x1f]').hasMatch(text);
  }

  Future<LocalBenchmarkReport> run({
    required String runLabel,
    void Function(int completed, int total)? onProgress,
  }) async {
    final samples = <LocalBenchmarkSample>[];
    for (var i = 0; i < cases.length; i++) {
      final c = cases[i];
      final sw = Stopwatch()..start();
      final handle = engine is ContextualChatEngine
          ? (engine as ContextualChatEngine).sendMessageWithHistory(
              userId: 'benchmark_user',
              threadId: 'benchmark_${c.id}',
              message: c.query,
              memoryContext: c.memoryContext,
              history: c.history,
            )
          : engine.sendMessage(
              userId: 'benchmark_user',
              threadId: 'benchmark_${c.id}',
              message: c.query,
              memoryContext: c.memoryContext,
            );

      final buf = StringBuffer();
      int? ttftMs;
      int? doneLatencyMs;
      double? tps;
      String? errMsg;

      await for (final ev in handle.stream) {
        switch (ev) {
          case DeltaEvent(:final text):
            buf.write(text);
          case DoneEvent(
            :final latencyMs,
            ttftMs: final eventTtftMs,
            :final tokensPerSecond,
          ):
            doneLatencyMs = latencyMs;
            ttftMs = eventTtftMs;
            tps = tokensPerSecond;
          case ErrorEvent(:final message):
            errMsg = message;
          default:
            break;
        }
      }
      sw.stop();

      final response = buf.toString().trim();
      final rep = computeRepetitionRatio(response);
      final garbled = hasGarbledChars(response);
      final noteDraft = NoteDraft.tryExtractFromText(response);

      final failures = <String>[];
      if (errMsg != null) failures.add(errMsg);
      if (response.isEmpty) failures.add('回复为空');
      if (rep > 0.35) failures.add('重复率过高(${rep.toStringAsFixed(2)})');
      if (garbled) failures.add('存在乱码字符');
      if (c.expectSaveNote && noteDraft == null) {
        failures.add('缺失合法 save_note JSON');
      }
      if (!c.expectSaveNote && noteDraft != null) {
        failures.add('非备忘场景误吐 save_note JSON');
      }
      if (c.mustContainAny.isNotEmpty &&
          !c.mustContainAny.any((kw) => response.contains(kw))) {
        failures.add('未命中核心关键词');
      }

      samples.add(
        LocalBenchmarkSample(
          caseItem: c,
          response: response,
          passed: failures.isEmpty,
          repetitionRatio: rep,
          hasGarbled: garbled,
          latencyMs: doneLatencyMs ?? sw.elapsedMilliseconds,
          ttftMs: ttftMs,
          tokensPerSecond: tps,
          failureReason: failures.isEmpty ? null : failures.join('；'),
        ),
      );
      onProgress?.call(i + 1, cases.length);
    }
    return LocalBenchmarkReport(runLabel: runLabel, samples: samples);
  }
}
