import '../models/calendar_event.dart';
import '../models/user_memory.dart';
import 'hybrid_router.dart';
import 'morning_brief_analyzer.dart';

/// M4d+：离线截图 OCR 解析出的可编辑日程/备忘确认草稿（含写前冲突检测、长期记忆与大模型建议）。
class ScreenshotDraftState {
  const ScreenshotDraftState({
    required this.rawText,
    required this.title,
    required this.start,
    required this.end,
    this.location,
    this.noteContent,
    this.isDegraded = false,
    this.degradedReason,
    this.isCalendarSaved = false,
    this.isNoteSaved = false,
    this.semanticSummary,
    this.aiAdvice,
    this.analysisSource = 'local_rule',
    this.isAnalyzing = false,
    this.conflicts = const [],
    this.conflictCheckNote,
    this.recalledMemories = const [],
    this.memoryCandidates = const [],
    this.savedMemoriesCount = 0,
    this.calendarFeedback,
    this.needsPermissionSettings = false,
  });

  final String rawText;
  final String title;
  final DateTime start;
  final DateTime end;
  final String? location;
  final String? noteContent;
  final bool isDegraded;
  final String? degradedReason;
  final bool isCalendarSaved;
  final bool isNoteSaved;

  /// 大模型一句话解读截图核心意图
  final String? semanticSummary;

  /// 写前行动建议（结合日程冲突与个人长期记忆）
  final String? aiAdvice;

  /// 分析来源：`local_llm` | `cloud_llm` | `local_rule`
  final String analysisSource;
  final bool isAnalyzing;

  /// 写入前基于真实系统日历算出的确定性冲突列表
  final List<CalendarConflict> conflicts;
  final String? conflictCheckNote;

  /// 本次截图命中的相关本地长期记忆
  final List<String> recalledMemories;

  /// 待沉淀的新长期记忆候选（用户写入日历时自动入库）
  final List<ExtractedMemory> memoryCandidates;
  final int savedMemoriesCount;

  /// 点击写入日历时的权限/失败即时反馈
  final String? calendarFeedback;
  final bool needsPermissionSettings;

  CalendarEventDraft toCalendarDraft() => CalendarEventDraft(
    title: title.trim().isEmpty ? '截图待确认日程' : title.trim(),
    start: start,
    end: end.isAfter(start) ? end : start.add(const Duration(hours: 1)),
    location: location?.trim().isEmpty ?? true ? null : location!.trim(),
    notes: rawText.trim().isEmpty ? null : rawText.trim(),
  );

  ScreenshotDraftState copyWith({
    String? title,
    DateTime? start,
    DateTime? end,
    String? location,
    String? noteContent,
    bool? isDegraded,
    String? degradedReason,
    bool clearDegradedReason = false,
    bool? isCalendarSaved,
    bool? isNoteSaved,
    String? semanticSummary,
    String? aiAdvice,
    String? analysisSource,
    bool? isAnalyzing,
    List<CalendarConflict>? conflicts,
    String? conflictCheckNote,
    List<String>? recalledMemories,
    List<ExtractedMemory>? memoryCandidates,
    int? savedMemoriesCount,
    String? calendarFeedback,
    bool clearCalendarFeedback = false,
    bool? needsPermissionSettings,
  }) {
    return ScreenshotDraftState(
      rawText: rawText,
      title: title ?? this.title,
      start: start ?? this.start,
      end: end ?? this.end,
      location: location ?? this.location,
      noteContent: noteContent ?? this.noteContent,
      isDegraded: isDegraded ?? this.isDegraded,
      degradedReason: clearDegradedReason
          ? null
          : (degradedReason ?? this.degradedReason),
      isCalendarSaved: isCalendarSaved ?? this.isCalendarSaved,
      isNoteSaved: isNoteSaved ?? this.isNoteSaved,
      semanticSummary: semanticSummary ?? this.semanticSummary,
      aiAdvice: aiAdvice ?? this.aiAdvice,
      analysisSource: analysisSource ?? this.analysisSource,
      isAnalyzing: isAnalyzing ?? this.isAnalyzing,
      conflicts: conflicts ?? this.conflicts,
      conflictCheckNote: conflictCheckNote ?? this.conflictCheckNote,
      recalledMemories: recalledMemories ?? this.recalledMemories,
      memoryCandidates: memoryCandidates ?? this.memoryCandidates,
      savedMemoriesCount: savedMemoriesCount ?? this.savedMemoriesCount,
      calendarFeedback: clearCalendarFeedback
          ? null
          : (calendarFeedback ?? this.calendarFeedback),
      needsPermissionSettings:
          needsPermissionSettings ?? this.needsPermissionSettings,
    );
  }
}

/// M4d 100% 离线截图文本去噪与规则兜底解析器（零网络请求）：
/// - 剔除 iPhone 状态栏时间/信号/运营商与常见聊天气泡界面噪声；
/// - 遇到乱码、畸形时间或残缺文本时绝不崩溃，安全降级为可手动编辑卡片（`isDegraded = true`）。
class OcrScheduleParser {
  const OcrScheduleParser._();

  static final RegExp _chromeNoiseLine = RegExp(
    r'^(?:\d{1,2}:\d{2}|[45]G|LTE|Wi-?Fi|\d{1,3}%|中国移动|中国联通|中国电信|'
    r'按住\s*说话|输入消息|发送|返回|完成|取消|微信|QQ|钉钉|飞书|<|‹|\.\.\.)$',
    caseSensitive: false,
  );

  static ScreenshotDraftState parse(
    String rawText, {
    DateTime? now,
    double confidence = 1.0,
  }) {
    final baseNow = now ?? DateTime.now();
    final trimmed = rawText.trim();
    final defaultStart = DateTime(
      baseNow.year,
      baseNow.month,
      baseNow.day,
      baseNow.hour + 1,
    );

    if (trimmed.isEmpty) {
      return ScreenshotDraftState(
        rawText: trimmed,
        title: '截图待确认日程',
        start: defaultStart,
        end: defaultStart.add(const Duration(hours: 1)),
        isDegraded: true,
        degradedReason: '未识别到有效文字，已降级为手动编辑模式',
      );
    }

    final rawLines = trimmed
        .split(RegExp(r'\r?\n'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final filteredLines = rawLines
        .where((line) => !_chromeNoiseLine.hasMatch(line))
        .toList();
    final lines = filteredLines.isNotEmpty ? filteredLines : rawLines;
    final cleanedText = lines.join('\n');

    final parsedDate = _extractDate(cleanedText, baseNow);
    final parsedTime = _extractTime(cleanedText);
    final location = _extractLocation(lines, cleanedText);
    final title = _extractTitle(lines);
    final hasPrivacyNote = HybridRouter.isPrivacySensitive(trimmed);

    final validCharCount = RegExp(
      r'[\u4e00-\u9fa5A-Za-z0-9]',
    ).allMatches(cleanedText).length;
    final cleanRatio = cleanedText.isEmpty ? 0.0 : validCharCount / cleanedText.length;

    final hasValidDateTime = parsedDate != null || parsedTime != null;
    final isDegraded =
        !hasValidDateTime || confidence < 0.45 || cleanRatio < 0.45;

    final datePart =
        parsedDate ?? DateTime(baseNow.year, baseNow.month, baseNow.day);
    final start = DateTime(
      datePart.year,
      datePart.month,
      datePart.day,
      parsedTime?.hour ?? defaultStart.hour,
      parsedTime?.minute ?? 0,
    );

    return ScreenshotDraftState(
      rawText: trimmed,
      title: title,
      start: start,
      end: start.add(const Duration(hours: 1)),
      location: location,
      noteContent: hasPrivacyNote ? trimmed : null,
      isDegraded: isDegraded,
      degradedReason: isDegraded
          ? '识别结果残缺或时间不完整，已降级为手动编辑模式，请核对后写入'
          : null,
    );
  }

  static DateTime? _extractDate(String text, DateTime now) {
    final iso = RegExp(r'(\d{4})[-/年](\d{1,2})[-/月](\d{1,2})').firstMatch(text);
    if (iso != null) {
      final y = int.tryParse(iso.group(1)!);
      final m = int.tryParse(iso.group(2)!);
      final d = int.tryParse(iso.group(3)!);
      if (y != null &&
          m != null &&
          d != null &&
          m >= 1 &&
          m <= 12 &&
          d >= 1 &&
          d <= 31) {
        return DateTime(y, m, d);
      }
    }

    final md = RegExp(r'(\d{1,2})月(\d{1,2})[日号]').firstMatch(text);
    if (md != null) {
      final m = int.tryParse(md.group(1)!);
      final d = int.tryParse(md.group(2)!);
      if (m != null && d != null && m >= 1 && m <= 12 && d >= 1 && d <= 31) {
        return DateTime(now.year, m, d);
      }
    }

    final today = DateTime(now.year, now.month, now.day);
    if (text.contains('后天')) return today.add(const Duration(days: 2));
    if (text.contains('明天') || text.contains('明早') || text.contains('明晚')) {
      return today.add(const Duration(days: 1));
    }
    if (text.contains('今天') || text.contains('今晚')) return today;
    return null;
  }

  static ({int hour, int minute})? _extractTime(String text) {
    final hm = RegExp(r'(?<!\d)(\d{1,2}):(\d{2})(?!\d)').firstMatch(text);
    if (hm != null) {
      final h = int.tryParse(hm.group(1)!);
      final m = int.tryParse(hm.group(2)!);
      if (h != null && m != null && h >= 0 && h <= 23 && m >= 0 && m <= 59) {
        return (hour: h, minute: m);
      }
    }

    final cn = RegExp(
      r'(上午|早上|中午|下午|晚上|明早|明晚)?\s*(\d{1,2})点(?:(半)|(\d{1,2})分?)?',
    ).firstMatch(text);
    if (cn != null) {
      final period = cn.group(1) ?? '';
      var h = int.tryParse(cn.group(2)!) ?? -1;
      final m = cn.group(3) != null
          ? 30
          : (int.tryParse(cn.group(4) ?? '0') ?? 0);
      if (h >= 0 && h <= 23 && m >= 0 && m <= 59) {
        if ((period == '下午' || period == '晚上' || period == '明晚') &&
            h >= 1 &&
            h <= 11) {
          h += 12;
        }
        return (hour: h, minute: m);
      }
    }
    return null;
  }

  static String? _extractLocation(List<String> lines, String fullText) {
    for (final line in lines) {
      final m = RegExp(r'(?:地点|地址|位置)[：:]\s*(.+)').firstMatch(line);
      if (m != null) {
        final loc = m.group(1)!.trim();
        if (loc.isNotEmpty) return loc;
      }
    }
    final inPlace = RegExp(
      r'在([\u4e00-\u9fa5A-Za-z0-9]{2,16})(?:碰|见|吃|开会|复查|面试|喝)',
    ).firstMatch(fullText);
    if (inPlace != null) return inPlace.group(1);
    return null;
  }

  static String _extractTitle(List<String> lines) {
    for (final line in lines) {
      final cleaned = line
          .replaceAll(RegExp(r'^微信群聊[：:]\s*'), '')
          .replaceAll(RegExp(r'[@#$%^&*?~`]+'), '')
          .trim();
      // 跳过纯数字或疑似顶部状态栏短碎片
      if (cleaned.length >= 2 && !RegExp(r'^\d{1,2}:\d{2}$').hasMatch(cleaned)) {
        return cleaned.length > 28 ? cleaned.substring(0, 28) : cleaned;
      }
    }
    return '截图待确认日程';
  }
}
