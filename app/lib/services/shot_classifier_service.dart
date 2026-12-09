import '../models/shot_memory.dart';
import 'receipt_ocr_parser.dart';

/// M9b · 端侧截图自动分类与摘要提炼（识别小票/支付截图，分流触发记账）。
class ShotClassification {
  const ShotClassification({
    required this.category,
    required this.summary,
    required this.tags,
    required this.isReceipt,
  });

  final ShotCategory category;
  final String summary;
  final List<String> tags;
  final bool isReceipt;
}

class ShotClassifierService {
  const ShotClassifierService();

  ShotClassification classify(String ocrText) {
    final trimmed = ocrText.trim();
    final lines = trimmed
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final summary = lines.isEmpty
        ? '空白截图'
        : lines.take(2).join(' · ').substring(
            0,
            lines.take(2).join(' · ').length.clamp(0, 48),
          );

    if (ReceiptOcrParser.isReceiptOrPaymentText(trimmed)) {
      return ShotClassification(
        category: ShotCategory.receipt,
        summary: summary,
        tags: _extractTags(trimmed, extra: '小票账单'),
        isReceipt: true,
      );
    }

    if (_anyHit(trimmed, [
      '小红书',
      '攻略',
      '打卡',
      '人均',
      '推荐',
      '咖啡馆',
      '餐厅',
      '旅游',
      '酒店',
      '路线',
      '门票',
    ])) {
      return ShotClassification(
        category: ShotCategory.guide,
        summary: summary,
        tags: _extractTags(trimmed, extra: '攻略'),
        isReceipt: false,
      );
    }

    if (_anyHit(trimmed, [
      '取件码',
      '保单',
      '保修',
      '身份证',
      '合同',
      '航班',
      '车次',
      '券码',
      '核销',
      '有效期',
      '户号',
    ])) {
      return ShotClassification(
        category: ShotCategory.voucher,
        summary: summary,
        tags: _extractTags(trimmed, extra: '凭证'),
        isReceipt: false,
      );
    }

    if (_anyHit(trimmed, ['微信', '群聊', '地址', '密码', '门禁', '电话', '约定'])) {
      return ShotClassification(
        category: ShotCategory.chatNote,
        summary: summary,
        tags: _extractTags(trimmed, extra: '备忘'),
        isReceipt: false,
      );
    }

    return ShotClassification(
      category: ShotCategory.other,
      summary: summary,
      tags: _extractTags(trimmed),
      isReceipt: false,
    );
  }

  List<String> _extractTags(String text, {String? extra}) {
    final tags = <String>[];
    if (extra != null) tags.add(extra);
    const candidates = [
      '咖啡',
      '美食',
      '旅游',
      '机票',
      '酒店',
      '保修',
      '快递',
      '优惠券',
      '打车',
      '外卖',
    ];
    for (final c in candidates) {
      if (text.contains(c) && !tags.contains(c)) {
        tags.add(c);
      }
      if (tags.length >= 4) break;
    }
    return tags;
  }

  bool _anyHit(String text, List<String> keywords) =>
      keywords.any(text.contains);
}
