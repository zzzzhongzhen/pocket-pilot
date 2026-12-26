import 'dart:convert';

import '../models/ledger_entry.dart';
import 'local_llm_bridge.dart';

/// M9a · 票据/支付截图离线解析结果。
class ReceiptParseResult {
  const ReceiptParseResult({
    required this.type,
    required this.amount,
    required this.merchant,
    required this.category,
    required this.occurredAt,
    this.address = '',
    this.note = '',
    this.confidence = 0.0,
    this.isReceiptLike = false,
  });

  final LedgerEntryType type;
  final double amount;
  final String merchant;
  final String category;
  final DateTime occurredAt;
  final String address;
  final String note;
  final double confidence;
  final bool isReceiptLike;

  LedgerEntry toDraftEntry({
    LedgerEntrySource source = LedgerEntrySource.camera,
    int? screenshotId,
  }) {
    return LedgerEntry(
      type: type,
      amount: amount,
      merchant: merchant,
      category: category,
      occurredAt: occurredAt,
      address: address,
      note: note,
      screenshotId: screenshotId,
      source: source,
      createdAt: DateTime.now(),
    );
  }
}

/// M9a · 离线 Vision OCR 票据解析器（正则快速路径 + 端侧 llama.cpp 语义兜底）。
class ReceiptOcrParser {
  ReceiptOcrParser({
    this.localLlm,
    this.enableLocalLlmFallback = false,
  });

  final LocalLlmBridge? localLlm;
  final bool enableLocalLlmFallback;

  static final RegExp _amountPriorityRegex = RegExp(
    r'(?:实付|合计|总计|应付|支付金额|付款金额|实收|金额)[:：\s]*[¥￥]?\s*(\d{1,6}(?:\.\d{1,2})?)',
  );
  static final RegExp _currencyRegex = RegExp(
    r'[¥￥]\s*(\d{1,6}(?:\.\d{1,2})?)',
  );
  static final RegExp _negativeCurrencyRegex = RegExp(
    r'-\s*[¥￥]?\s*(\d{1,6}(?:\.\d{1,2})?)',
  );
  static final RegExp _fullDateTimeRegex = RegExp(
    r'(20\d{2})[-/.年](\d{1,2})[-/.月](\d{1,2})日?(?:[\sT]+(\d{1,2}):(\d{2}))?',
  );
  static final RegExp _shortDateTimeRegex = RegExp(
    r'(\d{1,2})[-/月](\d{1,2})日?[\s]+(\d{1,2}):(\d{2})',
  );
  static final RegExp _addressRegex = RegExp(
    r'(?:地址|门店|位置)[:：\s]*([^\n]{4,40})|([^\n]{2,18}(?:路|街|道|巷|广场|大厦|中心|机场|站)[^\n]{0,16})',
  );

  /// 判断一段 OCR 文本是否属于小票/账单/支付截图（供 M9b 自动分流联动记账）。
  static bool isReceiptOrPaymentText(String ocrText) {
    final text = ocrText.trim();
    if (text.isEmpty) return false;
    final hasAmount =
        _amountPriorityRegex.hasMatch(text) ||
        _currencyRegex.hasMatch(text) ||
        _negativeCurrencyRegex.hasMatch(text);
    const receiptKeywords = [
      '实付',
      '支付成功',
      '付款成功',
      '账单详情',
      '微信支付',
      '支付宝',
      '收款方',
      '合计',
      '小计',
      '订单金额',
      '发票',
      '商户名称',
      '交易时间',
      '收银',
    ];
    final hits = receiptKeywords.where(text.contains).length;
    return hasAmount && hits >= 1;
  }

  /// M9d · 识别微信/支付宝账单列表长截图，拆解出多笔交易；若仅单笔则平滑回落为 `parse()`。
  Future<List<ReceiptParseResult>> parseBatch(
    String ocrText, {
    DateTime? now,
  }) async {
    final refNow = now ?? DateTime.now();
    final lines = ocrText
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (lines.isEmpty) return const [];

    final multiItems = _extractBillListItems(lines, refNow);
    if (multiItems.length >= 2) {
      return multiItems;
    }

    final single = await parse(ocrText, now: refNow);
    return [single];
  }

  /// M9d/M10 · 自然语言多笔口语记账解析：
  /// - 支持单句单笔（`"今天花了20块钱买菜"`）与单句多笔（`"今天吃饭花了120然后买苹果花了20"`）；
  /// - 若句子包含问答、规划、提醒/日历/备忘等混合非记账意图，返回空列表交由后续 AI/多意图引擎处理，绝不吞掉第二笔或误截断。
  List<ReceiptParseResult> tryParseNaturalLedgers(
    String rawText, {
    DateTime? now,
  }) {
    final text = rawText.trim();
    if (text.isEmpty || text.length > 160) return const [];

    if (RegExp(
      r'[？?]|多少|几块|吗$|呢$|规划|方案|建议|攻略|预算|对比|分析|怎么|为什么|能否|可不可以|买不买',
    ).hasMatch(text)) {
      return const [];
    }

    // 若混有明确的非记账动作词（提醒/日历/备忘），交给多意图拆解管线统一生成混合草稿卡
    if (RegExp(r'提醒我?|日历|日程|预约|开会|备忘|记住|记下.*(?:密码|证件|身份证|护照)').hasMatch(text)) {
      return const [];
    }

    final refNow = now ?? DateTime.now();
    var inheritedOccurredAt = _extractDateTime(text, refNow);
    if (text.contains('昨天')) {
      inheritedOccurredAt = refNow.subtract(const Duration(days: 1));
    } else if (text.contains('前天')) {
      inheritedOccurredAt = refNow.subtract(const Duration(days: 2));
    }

    final rawClauses = text
        .split(RegExp(r'(?:然后|接着|顺便|还有|另外|以及|并且|同时|[，,；;。])+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);

    if (rawClauses.length <= 1) {
      final single = _parseSingleNaturalLedgerClause(
        text,
        now: refNow,
        fallbackOccurredAt: inheritedOccurredAt,
      );
      if (single == null) return const [];
      return [single];
    }

    final results = <ReceiptParseResult>[];
    for (final clause in rawClauses) {
      // 忽略纯前缀引导语（如“帮我记一下”）
      if (RegExp(r'^(?:帮我|请)?(?:记一笔账?|记账|记录一下|记一下|今天|昨天|前天)$').hasMatch(clause)) {
        continue;
      }
      final parsed = _parseSingleNaturalLedgerClause(
        clause,
        now: refNow,
        fallbackOccurredAt: inheritedOccurredAt,
      );
      if (parsed == null) {
        // 存在无法归为记账的独立语义子句，整句交由 AI 多意图拆解，避免漏记其他事件
        return const [];
      }
      results.add(parsed);
    }
    return results;
  }

  /// M9d · 自然语言单句记账解析（如 `"今天花了20块钱买菜"` / `"昨晚打车35.5"` / `"收到报销500"`）。
  /// 仅当整句严格解析出 1 笔账单时返回；多笔或问答/规划/混合意图返回 null，避免吞掉后续金额。
  ReceiptParseResult? tryParseNaturalLedger(String rawText, {DateTime? now}) {
    final items = tryParseNaturalLedgers(rawText, now: now);
    if (items.length != 1) return null;
    return items.first;
  }

  ReceiptParseResult? _parseSingleNaturalLedgerClause(
    String rawClause, {
    required DateTime now,
    required DateTime fallbackOccurredAt,
  }) {
    final text = rawClause.trim();
    if (text.isEmpty || text.length > 80) return null;

    final isIncome = RegExp(
      r'收入|赚了|收到|到账|发工资|工资|报销|退款|进账',
    ).hasMatch(text);
    final isExpense = RegExp(
      r'花了|花掉|消费|买了|买菜|买|付了|支付|支出|充了|充值|请客|打车|外卖|记一笔|记账|开销|花去|花费|吃饭|喝',
    ).hasMatch(text);
    if (!isIncome && !isExpense) return null;

    final amountMatches = RegExp(
      r'(?:[¥￥]\s*(\d{1,6}(?:\.\d{1,2})?)|(\d{1,6}(?:\.\d{1,2})?)\s*(?:块钱|元|块|rmb|RMB)?)',
    ).allMatches(text).where((m) {
      // 排除明确的时间点数字（如 "10点" / "10:30"）
      final end = m.end;
      if (end < text.length && (text[end] == '点' || text[end] == ':' || text[end] == '：' || text[end] == '号' || text[end] == '月' || text[end] == '日')) {
        return false;
      }
      return true;
    }).toList(growable: false);

    // 单子句内出现多个金额（例如未加连接词的连写多笔），交由上层 AI 拆解，绝不静默丢掉第二笔
    if (amountMatches.length != 1) return null;
    final amountMatch = amountMatches.first;

    final rawNum = amountMatch.group(1) ?? amountMatch.group(2) ?? '';
    final amount = double.tryParse(rawNum) ?? 0.0;
    if (amount <= 0 || amount >= 1000000) return null;

    var occurredAt = fallbackOccurredAt;
    if (text.contains('昨天')) {
      occurredAt = now.subtract(const Duration(days: 1));
    } else if (text.contains('前天')) {
      occurredAt = now.subtract(const Duration(days: 2));
    } else if (text.contains('今天')) {
      occurredAt = _extractDateTime(text, now);
    }

    final type = isIncome && !isExpense
        ? LedgerEntryType.income
        : LedgerEntryType.expense;

    var cleaned = text
        .replaceAll(
          RegExp(r'^(?:帮我|请)?(?:记一笔账?|记账|记录一下|记一下)?'),
          '',
        )
        .replaceAll(
          RegExp(r'今天|昨天|前天|早上|上午|中午|下午|晚上|昨晚|刚才'),
          '',
        )
        .replaceAll(
          RegExp(r'[¥￥]?\s*\d{1,6}(?:\.\d{1,2})?\s*(?:块钱|元|块|rmb|RMB)?'),
          ' ',
        )
        .replaceAll(
          RegExp(r'花了|花掉了?|消费了?|支付了?|付了|支出|花去|花费|买了|收到|到账|记一笔|了'),
          ' ',
        )
        .replaceAll(RegExp(r'[，,。.!！\s]+'), ' ')
        .trim();

    if (cleaned.isEmpty) {
      if (text.contains('买菜')) {
        cleaned = '买菜';
      } else if (text.contains('打车')) {
        cleaned = '打车';
      } else if (text.contains('工资')) {
        cleaned = '工资';
      } else if (text.contains('报销')) {
        cleaned = '报销';
      } else {
        cleaned = type == LedgerEntryType.income ? '日常收入' : '日常消费';
      }
    }

    final category = _classifyCategory(text, cleaned, type);
    return ReceiptParseResult(
      type: type,
      amount: amount,
      merchant: cleaned,
      category: category,
      occurredAt: occurredAt,
      note: text,
      confidence: 0.92,
      isReceiptLike: true,
    );
  }

  List<ReceiptParseResult> _extractBillListItems(
    List<String> lines,
    DateTime refNow,
  ) {
    final skipSummaryOrHeader = RegExp(
      r'^(?:账单|全部账单|月账单|筛选|全部交易类型|收支分析|统计|更多)$|总支出|总收入|月支出|月收入|共\s*\d+\s*笔',
    );
    final lineAmountRegex = RegExp(
      r'(?<!\d)([+-])\s*[¥￥]?\s*(\d{1,6}(?:\.\d{1,2})?)(?!\d|:)|[¥￥]\s*(\d{1,6}(?:\.\d{1,2})?)|^\s*(\d{1,6}\.\d{2})\s*$',
    );
    final timeLineRegex = RegExp(
      r'(?:20\d{2}[-/.年]\d{1,2}[-/.月]\d{1,2})|(?:\d{1,2}[-/月]\d{1,2}日?\s+\d{1,2}:\d{2})|(?:今天|昨天|前天)\s*\d{1,2}:\d{2}',
    );

    final results = <ReceiptParseResult>[];
    final usedLineIndices = <int>{};

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (skipSummaryOrHeader.hasMatch(line)) continue;
      if (timeLineRegex.hasMatch(line) &&
          !RegExp(r'[¥￥]|\.\d{2}').hasMatch(line)) {
        continue;
      }

      final amtMatch = lineAmountRegex.firstMatch(line);
      if (amtMatch == null) continue;

      final sign = amtMatch.group(1);
      final numStr =
          amtMatch.group(2) ?? amtMatch.group(3) ?? amtMatch.group(4) ?? '';
      final amount = double.tryParse(numStr) ?? 0.0;
      if (amount <= 0) continue;

      // 收集本条交易上下文（当前行去金额 + 向上最多 2 行未消费非金额文本 + 向下 1 行时间）
      final contextLines = <String>[];
      final inlineTitle = line.replaceFirst(amtMatch.group(0)!, '').trim();
      if (inlineTitle.isNotEmpty && !timeLineRegex.hasMatch(inlineTitle)) {
        contextLines.add(inlineTitle);
      }

      for (var back = 1; back <= 2; back++) {
        final idx = i - back;
        if (idx < 0 || usedLineIndices.contains(idx)) break;
        final prev = lines[idx];
        if (skipSummaryOrHeader.hasMatch(prev) ||
            lineAmountRegex.hasMatch(prev)) {
          break;
        }
        if (!timeLineRegex.hasMatch(prev)) {
          contextLines.insert(0, prev);
          usedLineIndices.add(idx);
        } else {
          contextLines.add(prev);
          usedLineIndices.add(idx);
        }
      }

      var blockText = '$line\n${contextLines.join('\n')}';
      if (i + 1 < lines.length &&
          !usedLineIndices.contains(i + 1) &&
          timeLineRegex.hasMatch(lines[i + 1])) {
        blockText = '$blockText\n${lines[i + 1]}';
        usedLineIndices.add(i + 1);
      }
      usedLineIndices.add(i);

      final isIncome =
          sign == '+' ||
          _detectType(blockText) == LedgerEntryType.income;
      final type = isIncome ? LedgerEntryType.income : LedgerEntryType.expense;
      final merchant = contextLines
          .where((l) => !timeLineRegex.hasMatch(l) && l.length >= 2)
          .firstWhere(
            (_) => true,
            orElse: () => _extractMerchant(lines, blockText),
          );
      final occurredAt = _extractBillItemTime(blockText, refNow);
      final category = _classifyCategory(blockText, merchant, type);

      results.add(
        ReceiptParseResult(
          type: type,
          amount: amount,
          merchant: merchant,
          category: category,
          occurredAt: occurredAt,
          note: contextLines.take(2).join(' · '),
          confidence: 0.85,
          isReceiptLike: true,
        ),
      );
    }
    return results;
  }

  DateTime _extractBillItemTime(String text, DateTime fallback) {
    if (text.contains('昨天')) {
      final t = RegExp(r'(\d{1,2}):(\d{2})').firstMatch(text);
      final d = fallback.subtract(const Duration(days: 1));
      if (t != null) {
        return DateTime(
          d.year,
          d.month,
          d.day,
          int.tryParse(t.group(1)!) ?? d.hour,
          int.tryParse(t.group(2)!) ?? d.minute,
        );
      }
      return d;
    }
    if (text.contains('今天')) {
      final t = RegExp(r'(\d{1,2}):(\d{2})').firstMatch(text);
      if (t != null) {
        return DateTime(
          fallback.year,
          fallback.month,
          fallback.day,
          int.tryParse(t.group(1)!) ?? fallback.hour,
          int.tryParse(t.group(2)!) ?? fallback.minute,
        );
      }
    }
    return _extractDateTime(text, fallback);
  }

  /// 从 OCR 文本提取可编辑记账草稿；规则未覆盖且本地模型已就绪时用端侧 LLM 兜底。
  Future<ReceiptParseResult> parse(String ocrText, {DateTime? now}) async {
    final refNow = now ?? DateTime.now();
    final lines = ocrText
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    var amount = _extractAmount(ocrText);
    var merchant = _extractMerchant(lines, ocrText);
    final occurredAt = _extractDateTime(ocrText, refNow);
    var address = _extractAddress(ocrText);
    final type = _detectType(ocrText);
    var category = _classifyCategory(ocrText, merchant, type);
    final isReceipt = isReceiptOrPaymentText(ocrText) || amount > 0;

    if ((amount <= 0 || merchant == '未知商户') &&
        enableLocalLlmFallback &&
        localLlm != null) {
      final llmDraft = await _tryLocalLlmFallback(ocrText);
      if (llmDraft != null) {
        if (amount <= 0 && llmDraft.amount > 0) amount = llmDraft.amount;
        if (merchant == '未知商户' && llmDraft.merchant.isNotEmpty) {
          merchant = llmDraft.merchant;
        }
        if (address.isEmpty && llmDraft.address.isNotEmpty) {
          address = llmDraft.address;
        }
        if (llmDraft.category.isNotEmpty) {
          category = llmDraft.category;
        }
      }
    }

    var confidence = 0.35;
    if (amount > 0) confidence += 0.35;
    if (merchant != '未知商户') confidence += 0.15;
    if (address.isNotEmpty) confidence += 0.1;
    if (isReceipt) confidence += 0.05;

    return ReceiptParseResult(
      type: type,
      amount: amount,
      merchant: merchant,
      category: category,
      occurredAt: occurredAt,
      address: address,
      note: lines.take(2).join(' · '),
      confidence: confidence.clamp(0.0, 1.0),
      isReceiptLike: isReceipt,
    );
  }

  double _extractAmount(String text) {
    final priority = _amountPriorityRegex.firstMatch(text);
    if (priority != null) {
      return double.tryParse(priority.group(1) ?? '') ?? 0.0;
    }
    final neg = _negativeCurrencyRegex.firstMatch(text);
    if (neg != null) {
      return double.tryParse(neg.group(1) ?? '') ?? 0.0;
    }
    final matches = _currencyRegex.allMatches(text).toList();
    if (matches.isNotEmpty) {
      final values = matches
          .map((m) => double.tryParse(m.group(1) ?? '') ?? 0.0)
          .where((v) => v > 0)
          .toList();
      if (values.isNotEmpty) {
        values.sort();
        return values.last;
      }
    }
    return 0.0;
  }

  DateTime _extractDateTime(String text, DateTime fallback) {
    final full = _fullDateTimeRegex.firstMatch(text);
    if (full != null) {
      final y = int.tryParse(full.group(1) ?? '') ?? fallback.year;
      final m = int.tryParse(full.group(2) ?? '') ?? fallback.month;
      final d = int.tryParse(full.group(3) ?? '') ?? fallback.day;
      final hh = int.tryParse(full.group(4) ?? '') ?? fallback.hour;
      final mm = int.tryParse(full.group(5) ?? '') ?? fallback.minute;
      return DateTime(y, m, d, hh, mm);
    }
    final short = _shortDateTimeRegex.firstMatch(text);
    if (short != null) {
      final m = int.tryParse(short.group(1) ?? '') ?? fallback.month;
      final d = int.tryParse(short.group(2) ?? '') ?? fallback.day;
      final hh = int.tryParse(short.group(3) ?? '') ?? fallback.hour;
      final mm = int.tryParse(short.group(4) ?? '') ?? fallback.minute;
      return DateTime(fallback.year, m, d, hh, mm);
    }
    return fallback;
  }

  String _extractMerchant(List<String> lines, String text) {
    final explicit = RegExp(
      r'(?:商户名称|收款方|商家|门店)[:：\s]*([^\n]{2,28})',
    ).firstMatch(text);
    if (explicit != null) {
      return (explicit.group(1) ?? '').trim();
    }
    const skipWords = [
      '支付成功',
      '付款成功',
      '账单详情',
      '微信支付',
      '支付宝',
      '交易时间',
      '欢迎光临',
    ];
    for (final line in lines) {
      if (skipWords.any(line.contains)) continue;
      if (RegExp(r'^[¥￥\-\d\s.:/]+$').hasMatch(line)) continue;
      if (line.length >= 2 && line.length <= 28) {
        return line;
      }
    }
    return '未知商户';
  }

  String _extractAddress(String text) {
    final m = _addressRegex.firstMatch(text);
    if (m == null) return '';
    return (m.group(1) ?? m.group(2) ?? '').trim();
  }

  LedgerEntryType _detectType(String text) {
    if (text.contains('收款成功') ||
        text.contains('工资') ||
        text.contains('退款到账') ||
        text.contains('报销到账')) {
      return LedgerEntryType.income;
    }
    return LedgerEntryType.expense;
  }

  String _classifyCategory(String text, String merchant, LedgerEntryType type) {
    if (type == LedgerEntryType.income) {
      if (text.contains('报销')) return '报销';
      if (text.contains('工资')) return '工资';
      return '其他';
    }
    final combined = '$text $merchant'.toLowerCase();
    if (_anyHit(combined, [
      '咖啡',
      '星巴克',
      '瑞幸',
      '奶茶',
      '餐饮',
      '火锅',
      '烧烤',
      '面',
      '饭',
      '外卖',
      '美团',
      '麦当劳',
      '肯德基',
      '便利店',
      '全家',
      '罗森',
      '买菜',
      '菜市场',
      '生鲜',
      '水果',
      '早餐',
      '午餐',
      '晚餐',
      '夜宵',
      '小吃',
    ])) {
      return '餐饮';
    }
    if (_anyHit(combined, [
      '滴滴',
      '高德',
      '地铁',
      '公交',
      '高铁',
      '铁路',
      '12306',
      '停车',
      '加油',
      '打车',
    ])) {
      return '交通';
    }
    if (_anyHit(combined, ['酒店', '民宿', '机票', '景区', '门票', '携程', '飞猪'])) {
      return '旅行';
    }
    if (_anyHit(combined, ['电影', '演出', '剧本杀', 'ktv', '游戏', '会员'])) {
      return '娱乐';
    }
    if (_anyHit(combined, ['药店', '医院', '门诊', '体检', '挂号'])) {
      return '医疗';
    }
    if (_anyHit(combined, ['水电', '燃气', '物业', '房租', '宽带'])) {
      return '居住';
    }
    if (_anyHit(combined, ['淘宝', '京东', '拼多多', '优衣库', 'apple', '超市', '商场'])) {
      return '购物';
    }
    return '其他';
  }

  bool _anyHit(String haystack, List<String> needles) {
    return needles.any(haystack.contains);
  }

  Future<_LlmParsedFields?> _tryLocalLlmFallback(String ocrText) async {
    try {
      final runId = 'receipt-${DateTime.now().microsecondsSinceEpoch}';
      final prompt =
          '请从以下小票或支付截图OCR文本中提取 JSON，键为 amount(数字), merchant, address, category(餐饮/交通/购物/娱乐/旅行/居住/医疗/其他)：\n$ocrText';
      final buffer = StringBuffer();
      final completer = localLlm!.events
          .where((e) => e.runId == runId)
          .takeWhile((e) => e.type != 'done' && e.type != 'error')
          .forEach((e) {
            if (e.type == 'delta' && e.text != null) {
              buffer.write(e.text);
            }
          });
      await localLlm!.startGeneration(
        runId: runId,
        prompt: prompt,
        maxTokens: 160,
        temperature: 0.2,
      );
      await completer.timeout(const Duration(seconds: 6));
      final raw = buffer.toString();
      final match = RegExp(r'\{[\s\S]*\}').firstMatch(raw);
      if (match == null) return null;
      final map = jsonDecode(match.group(0)!);
      if (map is! Map) return null;
      return _LlmParsedFields(
        amount: (map['amount'] as num?)?.toDouble() ?? 0.0,
        merchant: (map['merchant'] as String?)?.trim() ?? '',
        address: (map['address'] as String?)?.trim() ?? '',
        category: (map['category'] as String?)?.trim() ?? '',
      );
    } catch (_) {
      return null;
    }
  }
}

class _LlmParsedFields {
  const _LlmParsedFields({
    required this.amount,
    required this.merchant,
    required this.address,
    required this.category,
  });

  final double amount;
  final String merchant;
  final String address;
  final String category;
}
