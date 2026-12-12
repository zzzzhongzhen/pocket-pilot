import 'dart:async';
import 'dart:convert';

import 'local_llm_bridge.dart';
import 'local_prompt_builder.dart';

enum LocalExtractedIntentKind {
  addReminder,
  addLedger,
  saveNote,
  chat;

  static LocalExtractedIntentKind fromWire(String raw) => switch (raw) {
    'add_reminder' => LocalExtractedIntentKind.addReminder,
    'add_ledger' => LocalExtractedIntentKind.addLedger,
    'save_note' => LocalExtractedIntentKind.saveNote,
    _ => LocalExtractedIntentKind.chat,
  };
}

class LocalIntentResult {
  const LocalIntentResult({
    required this.intent,
    required this.title,
    this.timeRaw = '',
    this.dueDate,
    this.amount = 0.0,
    this.category = '其他',
  });

  final LocalExtractedIntentKind intent;
  final String title;
  final String timeRaw;
  final DateTime? dueDate;
  final double amount;
  final String category;
}

/// 端侧 GBNF 语法约束意图与槽位抽取器：
/// 利用 llama.cpp 原生 Grammar Sampling 锁死小模型输出合法 JSON，根治复读与漏工具调用。
class LocalIntentExtractor {
  const LocalIntentExtractor(this.bridge);

  final LocalLlmBridge bridge;

  static const String intentGbnfGrammar = r'''
root   ::= "{" ws "\"intent\":" ws intent-val "," ws "\"title\":" ws string "," ws "\"time\":" ws string "," ws "\"amount\":" ws number "," ws "\"category\":" ws string ws "}"
intent-val ::= "\"add_reminder\"" | "\"add_ledger\"" | "\"save_note\"" | "\"chat\""
string ::= "\"" ([^"\\\x7F\x00-\x1F] | "\\" ["\\/bfnrt])* "\""
number ::= ("0" | [1-9] [0-9]*) ("." [0-9]+)?
ws     ::= [ \t\n]*
''';

  Future<LocalIntentResult?> extract(
    String userText, {
    DateTime? now,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final text = userText.trim();
    if (text.isEmpty) return null;
    final refNow = now ?? DateTime.now();
    final runId = 'intent-${refNow.microsecondsSinceEpoch}';
    final prompt = _buildFewShotPrompt(text, refNow);

    final buffer = StringBuffer();
    final doneCompleter = Completer<void>();
    late final StreamSubscription<NativeLlmEvent> sub;
    sub = bridge.events.listen(
      (ev) {
        if (ev.runId != runId) return;
        if (ev.type == 'delta' && ev.text != null) {
          buffer.write(ev.text);
        } else if (ev.type == 'done' || ev.type == 'error') {
          if (!doneCompleter.isCompleted) doneCompleter.complete();
        }
      },
      onError: (_) {
        if (!doneCompleter.isCompleted) doneCompleter.complete();
      },
    );

    try {
      await bridge.startGeneration(
        runId: runId,
        prompt: prompt,
        maxTokens: 96,
        temperature: 0.1,
        topP: 0.9,
        topK: 20,
        repeatPenalty: 1.05,
        grammar: intentGbnfGrammar,
      );
      await doneCompleter.future.timeout(timeout);
      return parseJsonOutput(buffer.toString(), now: refNow);
    } catch (_) {
      return null;
    } finally {
      await sub.cancel();
    }
  }

  static LocalIntentResult? parseJsonOutput(String raw, {DateTime? now}) {
    final match = RegExp(r'\{[\s\S]*\}').firstMatch(raw);
    if (match == null) return null;
    try {
      final decoded = jsonDecode(match.group(0)!);
      if (decoded is! Map) return null;
      final intent = LocalExtractedIntentKind.fromWire(
        decoded['intent']?.toString().trim() ?? 'chat',
      );
      final title = decoded['title']?.toString().trim() ?? '';
      final timeRaw = decoded['time']?.toString().trim() ?? '';
      final amount = (decoded['amount'] as num?)?.toDouble() ?? 0.0;
      final category = decoded['category']?.toString().trim() ?? '其他';
      final dueDate = parseDateTime(timeRaw, now: now);
      return LocalIntentResult(
        intent: intent,
        title: title,
        timeRaw: timeRaw,
        dueDate: dueDate,
        amount: amount,
        category: category.isEmpty ? '其他' : category,
      );
    } catch (_) {
      return null;
    }
  }

  static DateTime? parseDateTime(String raw, {DateTime? now}) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    final iso = DateTime.tryParse(text.replaceFirst(' ', 'T'));
    if (iso != null) return iso;

    final refNow = now ?? DateTime.now();
    final hm = RegExp(r'(\d{1,2})[:：](\d{2})').firstMatch(text);
    final hh = hm != null ? int.tryParse(hm.group(1)!) ?? 9 : 9;
    final mm = hm != null ? int.tryParse(hm.group(2)!) ?? 0 : 0;
    if (text.contains('明天')) {
      final d = refNow.add(const Duration(days: 1));
      return DateTime(d.year, d.month, d.day, hh, mm);
    }
    if (text.contains('后天')) {
      final d = refNow.add(const Duration(days: 2));
      return DateTime(d.year, d.month, d.day, hh, mm);
    }
    if (text.contains('今天')) {
      return DateTime(refNow.year, refNow.month, refNow.day, hh, mm);
    }
    return null;
  }

  static String _buildFewShotPrompt(String userText, DateTime now) {
    final nowStr = LocalPromptBuilder.formatNow(now);
    return '<|im_start|>system\n'
        '当前时间：$nowStr。\n'
        '请将用户输入提取为 JSON：'
        'intent 为 add_reminder(提醒/待办/截止)、add_ledger(花钱/收入记账)、save_note(私人备忘)、chat(问答闲聊)。\n'
        '示例1："明天7点前必须完成简历改写" -> {"intent":"add_reminder","title":"完成简历改写","time":"明天 07:00","amount":0,"category":"其他"}\n'
        '示例2："打车花了35元" -> {"intent":"add_ledger","title":"打车","time":"今天","amount":35,"category":"交通"}\n'
        '示例3："推荐一本好书" -> {"intent":"chat","title":"","time":"","amount":0,"category":"其他"}<|im_end|>\n'
        '<|im_start|>user\n'
        '$userText<|im_end|>\n'
        '<|im_start|>assistant\n';
  }
}
