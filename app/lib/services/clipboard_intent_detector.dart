import 'hybrid_router.dart';

/// 剪贴板意图命中摘要（纯本地规则检测，绝不静默上传剪贴板）。
class ClipboardIntentSuggestion {
  const ClipboardIntentSuggestion({
    required this.rawText,
    required this.fingerprint,
    required this.summaryLabel,
  });

  final String rawText;
  final int fingerprint;
  final String summaryLabel;
}

/// M6b · 纯本地剪贴板日程/待办意图感知器：
/// - 在用户从微信/飞书/短信复制通知切回 App 时，纯本地 0 网络初筛；
/// - 主动过滤纯 URL、极短闲聊、验证码与高敏隐私文本，绝不骚扰用户。
class ClipboardIntentDetector {
  const ClipboardIntentDetector();

  static final RegExp _urlOnlyRe = RegExp(
    r'^https?://\S+$',
    caseSensitive: false,
  );
  static final RegExp _otpRe = RegExp(
    r'验证码|动态码|校验码|登录码|取件码',
    caseSensitive: false,
  );
  static final RegExp _timeHintRe = RegExp(
    r'今天|明天|后天|大后天|下周|本周|周[一二三四五六日天]|星期[一二三四五六日天]|'
    r'\d{1,2}月\d{1,2}[日号]|\d{1,2}[:：点]\d{0,2}|上午|下午|晚上|明早|明晚',
  );
  static final RegExp _actionHintRe = RegExp(
    r'会议|评审|复盘|面试|约|聚餐|吃饭|体检|挂号|预约|高铁|航班|值机|出发|'
    r'提醒|截止|提交|报销|开会|讨论|汇报|见面|活动|培训',
  );

  ClipboardIntentSuggestion? detect(
    String? raw, {
    Set<int> dismissedFingerprints = const {},
  }) {
    final text = raw?.trim() ?? '';
    if (text.length < 8 || text.length > 800) return null;
    if (_urlOnlyRe.hasMatch(text)) return null;
    if (_otpRe.hasMatch(text) || HybridRouter.isPrivacySensitive(text)) {
      return null;
    }

    final hasTime = _timeHintRe.hasMatch(text);
    final hasAction = _actionHintRe.hasMatch(text);
    if (!hasTime || !hasAction) return null;

    final fp = text.hashCode;
    if (dismissedFingerprints.contains(fp)) return null;

    final preview = text.replaceAll(RegExp(r'\s+'), ' ');
    final clipped = preview.length > 26
        ? '${preview.substring(0, 26)}…'
        : preview;
    return ClipboardIntentSuggestion(
      rawText: text,
      fingerprint: fp,
      summaryLabel: '检测到日程/待办通知：「$clipped」',
    );
  }
}
