import 'dart:async';
import 'dart:convert';

import '../models/unified_action_draft.dart';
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

enum LocalDraftExtractionMode { drafts, chat }

class LocalDraftExtractionResult {
  const LocalDraftExtractionResult({
    required this.mode,
    required this.drafts,
    this.rawJson = '',
  });

  final LocalDraftExtractionMode mode;
  final List<UnifiedActionDraft> drafts;
  final String rawJson;

  bool get hasActionableDrafts =>
      mode == LocalDraftExtractionMode.drafts && drafts.isNotEmpty;
}

/// 端侧 GBNF 语法约束意图与多条目草稿拆解引擎：
/// 利用 llama.cpp 原生 Grammar Sampling 锁死小模型输出 100% 合法 JSON，
/// 支持单次推理拆出多条记账 / 日历 / 提醒 / 备忘草稿，替代脆弱正则抢跑。
class LocalIntentExtractor {
  const LocalIntentExtractor(this.bridge);

  final LocalLlmBridge bridge;

  /// M9f 兼容单条语法
  static const String intentGbnfGrammar = r'''
root   ::= "{" ws "\"intent\":" ws intent-val "," ws "\"title\":" ws string "," ws "\"time\":" ws string "," ws "\"amount\":" ws number "," ws "\"category\":" ws string ws "}"
intent-val ::= "\"add_reminder\"" | "\"add_ledger\"" | "\"save_note\"" | "\"chat\""
string ::= "\"" ([^"\\\x7F\x00-\x1F] | "\\" ["\\/bfnrt])* "\""
number ::= ("0" | [1-9] [0-9]*) ("." [0-9]+)?
ws     ::= [ \t\n]*
''';

  /// M11 数组版 GBNF 语法：单次推理拆解 0..N 条结构化草稿（ledger/calendar/reminder/note）或判为纯对话 chat。
  static const String draftsGbnfGrammar = r'''
root         ::= "{" ws "\"mode\":" ws mode-val "," ws "\"drafts\":" ws draft-list ws "}"
mode-val     ::= "\"drafts\"" | "\"chat\""
draft-list   ::= "[" ws (draft (ws "," ws draft)*)? ws "]"
draft        ::= "{" ws "\"kind\":" ws kind-val "," ws "\"title\":" ws string "," ws "\"amount\":" ws number "," ws "\"ledger_type\":" ws ledger-type "," ws "\"category\":" ws category-val "," ws "\"time\":" ws string "," ws "\"location\":" ws string ws "}"
kind-val     ::= "\"ledger\"" | "\"calendar\"" | "\"reminder\"" | "\"note\""
ledger-type  ::= "\"expense\"" | "\"income\""
category-val ::= "\"餐饮\"" | "\"交通\"" | "\"购物\"" | "\"旅行\"" | "\"居住\"" | "\"医疗\"" | "\"娱乐\"" | "\"报销\"" | "\"工资\"" | "\"其他\""
string       ::= "\"" ([^"\\\x7F\x00-\x1F] | "\\" ["\\/bfnrt])* "\""
number       ::= ("0" | [1-9] [0-9]*) ("." [0-9]+)?
ws           ::= [ \t\n]*
''';

  /// M11 核心入口：用端侧 Qwen2.5 + 数组版 GBNF 真正理解整段口语或 OCR 文本并拆解多条草稿。
  Future<LocalDraftExtractionResult?> extractDrafts(
    String userText, {
    DateTime? now,
    Duration timeout = const Duration(seconds: 10),
    bool isOcrBatch = false,
  }) async {
    final text = userText.trim();
    if (text.isEmpty) return null;
    final refNow = now ?? DateTime.now();
    final runId = 'drafts-${refNow.microsecondsSinceEpoch}';
    final prompt = _buildDraftsFewShotPrompt(
      text,
      refNow,
      isOcrBatch: isOcrBatch,
    );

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
        maxTokens: 220,
        temperature: 0.1,
        topP: 0.9,
        topK: 20,
        repeatPenalty: 1.05,
        grammar: draftsGbnfGrammar,
      );
      await doneCompleter.future.timeout(timeout);
      return parseDraftsJsonOutput(
        buffer.toString(),
        now: refNow,
        sourceNote: text,
      );
    } catch (_) {
      return null;
    } finally {
      await sub.cancel();
    }
  }

  /// 静态解析数组版 GBNF 输出（自动清洗空标题、非法金额 <= 0、去重与上限 5 条）。
  static LocalDraftExtractionResult? parseDraftsJsonOutput(
    String raw, {
    DateTime? now,
    String sourceNote = '',
  }) {
    final match = RegExp(r'\{[\s\S]*\}').firstMatch(raw);
    if (match == null) return null;
    final jsonText = match.group(0)!;
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return null;

      // 兼容数组版 schema
      if (decoded.containsKey('mode') || decoded.containsKey('drafts')) {
        final modeStr = decoded['mode']?.toString().trim() ?? 'chat';
        final mode = modeStr == 'drafts'
            ? LocalDraftExtractionMode.drafts
            : LocalDraftExtractionMode.chat;
        if (mode == LocalDraftExtractionMode.chat) {
          return LocalDraftExtractionResult(
            mode: LocalDraftExtractionMode.chat,
            drafts: const [],
            rawJson: jsonText,
          );
        }

        final rawList = decoded['drafts'];
        if (rawList is! List) {
          return LocalDraftExtractionResult(
            mode: LocalDraftExtractionMode.chat,
            drafts: const [],
            rawJson: jsonText,
          );
        }

        final drafts = <UnifiedActionDraft>[];
        final seenKeys = <String>{};
        for (var i = 0; i < rawList.length && drafts.length < 5; i++) {
          final item = rawList[i];
          if (item is! Map) continue;
          final kindRaw = item['kind']?.toString().trim() ?? 'note';
          final kind = UnifiedActionKind.fromWire(kindRaw);
          final title = item['title']?.toString().trim() ?? '';
          final amount = (item['amount'] as num?)?.toDouble() ?? 0.0;
          final ledgerType =
              item['ledger_type']?.toString().trim() ?? 'expense';
          final category = item['category']?.toString().trim() ?? '其他';
          final timeRaw = item['time']?.toString().trim() ?? '';
          final location = item['location']?.toString().trim() ?? '';

          if (title.isEmpty) continue;
          if (kind == UnifiedActionKind.ledger && amount <= 0) continue;

          final parsedTime = parseDateTime(timeRaw, now: now);
          final dedupKey =
              '${kind.name}|$title|${amount.toStringAsFixed(2)}|$timeRaw';
          if (!seenKeys.add(dedupKey)) continue;

          drafts.add(
            UnifiedActionDraft(
              id: 'gbnf_draft_${drafts.length}',
              kind: kind,
              title: title,
              amount: kind == UnifiedActionKind.ledger ? amount : 0.0,
              category: category.isEmpty ? '其他' : category,
              isIncome: ledgerType == 'income',
              startTime: parsedTime,
              endTime: kind == UnifiedActionKind.calendar && parsedTime != null
                  ? parsedTime.add(const Duration(hours: 1))
                  : null,
              location: location,
              notes: sourceNote,
            ),
          );
        }

        return LocalDraftExtractionResult(
          mode: drafts.isEmpty
              ? LocalDraftExtractionMode.chat
              : LocalDraftExtractionMode.drafts,
          drafts: drafts,
          rawJson: jsonText,
        );
      }

      // 向下兼容旧单条格式
      final legacy = parseJsonOutput(jsonText, now: now);
      if (legacy == null || legacy.intent == LocalExtractedIntentKind.chat) {
        return LocalDraftExtractionResult(
          mode: LocalDraftExtractionMode.chat,
          drafts: const [],
          rawJson: jsonText,
        );
      }
      final kind = switch (legacy.intent) {
        LocalExtractedIntentKind.addLedger => UnifiedActionKind.ledger,
        LocalExtractedIntentKind.addReminder => UnifiedActionKind.reminder,
        LocalExtractedIntentKind.saveNote => UnifiedActionKind.note,
        LocalExtractedIntentKind.chat => UnifiedActionKind.note,
      };
      if (legacy.title.isEmpty ||
          (kind == UnifiedActionKind.ledger && legacy.amount <= 0)) {
        return LocalDraftExtractionResult(
          mode: LocalDraftExtractionMode.chat,
          drafts: const [],
          rawJson: jsonText,
        );
      }
      return LocalDraftExtractionResult(
        mode: LocalDraftExtractionMode.drafts,
        drafts: [
          UnifiedActionDraft(
            id: 'gbnf_draft_0',
            kind: kind,
            title: legacy.title,
            amount: kind == UnifiedActionKind.ledger ? legacy.amount : 0.0,
            category: legacy.category,
            startTime: legacy.dueDate,
            notes: sourceNote,
          ),
        ],
        rawJson: jsonText,
      );
    } catch (_) {
      return null;
    }
  }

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

  /// 轻量前置护栏：明确问句、预算规划或纯问候直接跳过草稿提取，节省端侧 prefill 时间并防误弹草稿卡。
  static bool shouldSkipDraftExtraction(String rawText) {
    final text = rawText.trim();
    if (text.length < 4) return true;
    if (text.endsWith('？') || text.endsWith('?')) return true;
    if (RegExp(
      r'^(?:你好|嗨|hi|hello|早上好|晚安|谢谢|辛苦了|在吗)[!！。.？?]*$',
      caseSensitive: false,
    ).hasMatch(text)) {
      return true;
    }
    if (RegExp(
      r'怎么|为什么|规划|方案|攻略|对比|分析|推荐|买不买|划不划算|多少|几块|吗$|呢$',
    ).hasMatch(text)) {
      return true;
    }
    return false;
  }

  static DateTime? parseDateTime(String raw, {DateTime? now}) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    final iso = DateTime.tryParse(text.replaceFirst(' ', 'T'));
    if (iso != null) return iso;

    final refNow = now ?? DateTime.now();
    var hh = refNow.hour;
    var mm = refNow.minute;
    var hasExplicitTime = false;

    final hm = RegExp(r'(\d{1,2})[:：](\d{2})').firstMatch(text);
    if (hm != null) {
      hh = (int.tryParse(hm.group(1)!) ?? 9).clamp(0, 23);
      mm = (int.tryParse(hm.group(2)!) ?? 0).clamp(0, 59);
      hasExplicitTime = true;
    } else {
      final cnHour = RegExp(r'(\d{1,2})\s*点(?:\s*(半|\d{1,2})\s*分?)?').firstMatch(text);
      if (cnHour != null) {
        hh = (int.tryParse(cnHour.group(1)!) ?? 9).clamp(0, 23);
        final minPart = cnHour.group(2);
        mm = minPart == '半' ? 30 : (int.tryParse(minPart ?? '') ?? 0).clamp(0, 59);
        hasExplicitTime = true;
      }
    }

    if (hasExplicitTime && (text.contains('下午') || text.contains('晚上') || text.contains('今晚')) && hh < 12) {
      hh += 12;
    }
    if (!hasExplicitTime) {
      if (text.contains('早上') || text.contains('明早') || text.contains('上午')) {
        hh = 9;
        mm = 0;
      } else if (text.contains('中午')) {
        hh = 12;
        mm = 0;
      } else if (text.contains('下午')) {
        hh = 15;
        mm = 0;
      } else if (text.contains('晚上') || text.contains('今晚') || text.contains('昨晚')) {
        hh = 20;
        mm = 0;
      }
    }

    if (text.contains('明天') || text.contains('明早')) {
      final d = refNow.add(const Duration(days: 1));
      return DateTime(d.year, d.month, d.day, hasExplicitTime ? hh : 9, hasExplicitTime ? mm : 0);
    }
    if (text.contains('后天')) {
      final d = refNow.add(const Duration(days: 2));
      return DateTime(d.year, d.month, d.day, hasExplicitTime ? hh : 9, hasExplicitTime ? mm : 0);
    }
    if (text.contains('昨天') || text.contains('昨晚')) {
      final d = refNow.subtract(const Duration(days: 1));
      return DateTime(d.year, d.month, d.day, hh, mm);
    }
    if (text.contains('前天')) {
      final d = refNow.subtract(const Duration(days: 2));
      return DateTime(d.year, d.month, d.day, hh, mm);
    }
    if (text.contains('今天') || text.contains('今晚') || hasExplicitTime) {
      return DateTime(refNow.year, refNow.month, refNow.day, hh, mm);
    }
    return null;
  }

  static String _buildDraftsFewShotPrompt(
    String userText,
    DateTime now, {
    bool isOcrBatch = false,
  }) {
    final nowStr = LocalPromptBuilder.formatNow(now);
    final sceneHint = isOcrBatch
        ? '以下是离线截图 OCR 文本，请拆解出所有可落地的记账/日历/提醒/备忘条目（忽略状态栏杂讯），mode 填 "drafts"。'
        : '请理解用户输入：若包含记账(ledger)、日程(calendar)、提醒(reminder)或备忘(note)，输出 mode="drafts" 并把每件事分别拆成独立条目；若只是闲聊/提问/咨询建议，输出 mode="chat" 且 drafts=[]。';
    return '<|im_start|>system\n'
        '当前时间：$nowStr。\n'
        '$sceneHint\n'
        '注意：同一句话包含多笔消费或多件事时，必须拆成多条对象，严禁合并金额或漏记；若输入来自语音听写存在明显同音错字（如“米刀”应为“美刀”、英文工具名拼写误认），请按语义自动纠正。\n'
        '示例1："今天吃饭花了120然后买苹果花了20" -> {"mode":"drafts","drafts":[{"kind":"ledger","title":"吃饭","amount":120,"ledger_type":"expense","category":"餐饮","time":"今天","location":""},{"kind":"ledger","title":"买苹果","amount":20,"ledger_type":"expense","category":"购物","time":"今天","location":""}]}\n'
        '示例2："明天7点前改简历顺便打车花了35" -> {"mode":"drafts","drafts":[{"kind":"reminder","title":"改简历","amount":0,"ledger_type":"expense","category":"其他","time":"明天 07:00","location":""},{"kind":"ledger","title":"打车","amount":35,"ledger_type":"expense","category":"交通","time":"今天","location":""}]}\n'
        '示例3："推荐一本好书" -> {"mode":"chat","drafts":[]}<|im_end|>\n'
        '<|im_start|>user\n'
        '$userText<|im_end|>\n'
        '<|im_start|>assistant\n';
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
