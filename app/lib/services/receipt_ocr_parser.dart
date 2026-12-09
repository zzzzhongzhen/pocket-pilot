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
