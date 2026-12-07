import 'dart:convert';

import '../models/calendar_event.dart';
import '../models/reminder_item.dart';
import '../models/user_memory.dart';
import 'hybrid_router.dart';
import 'morning_brief_analyzer.dart';

class MultiActionCalendarItem {
  const MultiActionCalendarItem({
    required this.title,
    required this.start,
    required this.end,
    this.location,
    this.notes,
    this.selected = true,
    this.isSaved = false,
    this.conflicts = const [],
  });

  final String title;
  final DateTime start;
  final DateTime end;
  final String? location;
  final String? notes;
  final bool selected;
  final bool isSaved;
  final List<CalendarConflict> conflicts;

  CalendarEventDraft toDraft() => CalendarEventDraft(
    title: title,
    start: start,
    end: end.isAfter(start) ? end : start.add(const Duration(hours: 1)),
    location: location,
    notes: notes,
  );

  MultiActionCalendarItem copyWith({
    bool? selected,
    bool? isSaved,
    List<CalendarConflict>? conflicts,
  }) {
    return MultiActionCalendarItem(
      title: title,
      start: start,
      end: end,
      location: location,
      notes: notes,
      selected: selected ?? this.selected,
      isSaved: isSaved ?? this.isSaved,
      conflicts: conflicts ?? this.conflicts,
    );
  }
}

class MultiActionReminderItem {
  const MultiActionReminderItem({
    required this.title,
    this.dueDate,
    this.notes,
    this.selected = true,
    this.isSaved = false,
  });

  final String title;
  final DateTime? dueDate;
  final String? notes;
  final bool selected;
  final bool isSaved;

  ReminderDraft toDraft() => ReminderDraft(
    title: title,
    dueDate: dueDate,
    notes: notes,
  );

  MultiActionReminderItem copyWith({bool? selected, bool? isSaved}) {
    return MultiActionReminderItem(
      title: title,
      dueDate: dueDate,
      notes: notes,
      selected: selected ?? this.selected,
      isSaved: isSaved ?? this.isSaved,
    );
  }
}

class MultiActionMemoryItem {
  const MultiActionMemoryItem({
    required this.category,
    required this.content,
    required this.isPrivate,
    this.selected = true,
    this.isSaved = false,
  });

  final MemoryCategory category;
  final String content;
  final bool isPrivate;
  final bool selected;
  final bool isSaved;

  ExtractedMemory toExtracted() => ExtractedMemory(
    category: category,
    factKey: 'bundle_${category.name}_${content.hashCode.abs()}',
    content: content,
    isPrivate: isPrivate || HybridRouter.isPrivacySensitive(content),
  );

  MultiActionMemoryItem copyWith({bool? selected, bool? isSaved}) {
    return MultiActionMemoryItem(
      category: category,
      content: content,
      isPrivate: isPrivate,
      selected: selected ?? this.selected,
      isSaved: isSaved ?? this.isSaved,
    );
  }
}

/// M6c · 跨孤岛多意图组合行动卡状态（同时涵盖系统日历 + 系统提醒事项 + 长期记忆）。
class MultiActionBundleState {
  const MultiActionBundleState({
    required this.summary,
    this.calendarEvents = const [],
    this.reminders = const [],
    this.memories = const [],
    this.isExecuting = false,
    this.feedbackMessage,
  });

  final String summary;
  final List<MultiActionCalendarItem> calendarEvents;
  final List<MultiActionReminderItem> reminders;
  final List<MultiActionMemoryItem> memories;
  final bool isExecuting;
  final String? feedbackMessage;

  int get totalCount =>
      calendarEvents.length + reminders.length + memories.length;

  bool get allSelectedSaved {
    final calDone = calendarEvents.where((e) => e.selected).every((e) => e.isSaved);
    final remDone = reminders.where((e) => e.selected).every((e) => e.isSaved);
    final memDone = memories.where((e) => e.selected).every((e) => e.isSaved);
    final anySelected =
        calendarEvents.any((e) => e.selected) ||
        reminders.any((e) => e.selected) ||
        memories.any((e) => e.selected);
    return anySelected && calDone && remDone && memDone;
  }

  MultiActionBundleState copyWith({
    List<MultiActionCalendarItem>? calendarEvents,
    List<MultiActionReminderItem>? reminders,
    List<MultiActionMemoryItem>? memories,
    bool? isExecuting,
    String? feedbackMessage,
    bool clearFeedback = false,
  }) {
    return MultiActionBundleState(
      summary: summary,
      calendarEvents: calendarEvents ?? this.calendarEvents,
      reminders: reminders ?? this.reminders,
      memories: memories ?? this.memories,
      isExecuting: isExecuting ?? this.isExecuting,
      feedbackMessage: clearFeedback
          ? null
          : (feedbackMessage ?? this.feedbackMessage),
    );
  }
}

/// M6c · 双源多意图拆解器：
/// 1. 优先解析云端/端侧 LLM 输出的 `multi_action` JSON 协议块；
/// 2. 离线/小模型未输出协议块时，使用纯本地确定性规则自动拆解「日程 + 提前提醒 + 顺便记一下/偏好」复合句。
class MultiActionParser {
  const MultiActionParser._();

  static final RegExp _fencedJsonRe = RegExp(
    r'```(?:json)?\s*(\{[\s\S]*?\})\s*```',
    caseSensitive: false,
  );

  static MultiActionBundleState? tryExtractFromAssistantJson(
    String assistantText, {
    List<CalendarEventItem> existingEvents = const [],
  }) {
    for (final match in _fencedJsonRe.allMatches(assistantText)) {
      final raw = match.group(1) ?? '';
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic>) continue;
        if (decoded['action']?.toString() != 'multi_action') continue;

        final cals = <MultiActionCalendarItem>[];
        final rawCals = decoded['calendar_events'];
        if (rawCals is List) {
          for (final item in rawCals.whereType<Map<Object?, Object?>>()) {
            final map = Map<String, Object?>.from(item);
            final title = map['title']?.toString().trim() ?? '';
            final start = DateTime.tryParse(map['start_iso']?.toString() ?? '');
            if (title.isEmpty || start == null) continue;
            final end =
                DateTime.tryParse(map['end_iso']?.toString() ?? '') ??
                start.add(const Duration(hours: 1));
            final safeEnd = end.isAfter(start)
                ? end
                : start.add(const Duration(hours: 1));
            final conflicts = _detectConflicts(title, start, safeEnd, existingEvents);
            cals.add(
              MultiActionCalendarItem(
                title: title,
                start: start,
                end: safeEnd,
                location: _nullIfEmpty(map['location']?.toString()),
                notes: _nullIfEmpty(map['notes']?.toString()),
                conflicts: conflicts,
              ),
            );
          }
        }

        final rems = <MultiActionReminderItem>[];
        final rawRems = decoded['reminders'];
        if (rawRems is List) {
          for (final item in rawRems.whereType<Map<Object?, Object?>>()) {
            final map = Map<String, Object?>.from(item);
            final title = map['title']?.toString().trim() ?? '';
            if (title.isEmpty) continue;
            final due = DateTime.tryParse(map['due_iso']?.toString() ?? '');
            rems.add(
              MultiActionReminderItem(
                title: title,
                dueDate: due,
                notes: _nullIfEmpty(map['notes']?.toString()),
              ),
            );
          }
        }

        final mems = <MultiActionMemoryItem>[];
        final rawMems = decoded['memories'];
        if (rawMems is List) {
          for (final item in rawMems.whereType<Map<Object?, Object?>>()) {
            final map = Map<String, Object?>.from(item);
            final content = map['content']?.toString().trim() ?? '';
            if (content.isEmpty) continue;
            final cat = _parseCategory(map['category']?.toString());
            final isPriv =
                map['is_private'] == true ||
                HybridRouter.isPrivacySensitive(content);
            mems.add(
              MultiActionMemoryItem(
                category: cat,
                content: content,
                isPrivate: isPriv,
              ),
            );
          }
        }

        if (cals.isEmpty && rems.isEmpty && mems.isEmpty) continue;
        final summary =
            _nullIfEmpty(decoded['summary']?.toString()) ??
            _buildSummary(cals.length, rems.length, mems.length);
        return MultiActionBundleState(
          summary: summary,
          calendarEvents: cals,
          reminders: rems,
          memories: mems,
        );
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// 纯本地确定性多意图复合句拆解器（至少命中 2 类意图时触发，保证断网也能拆解复合指令）。
  static MultiActionBundleState? tryParseFromUserText(
    String rawText, {
    DateTime? now,
    List<CalendarEventItem> existingEvents = const [],
  }) {
    final text = rawText.trim();
    if (text.length < 10) return null;

    final baseNow = now ?? DateTime.now();
    final clauses = text
        .split(RegExp(r'[，,。；;\n]+'))
        .map((c) => c.trim())
        .where((c) => c.isNotEmpty)
        .toList();
    if (clauses.length < 2) return null;

    final cals = <MultiActionCalendarItem>[];
    final rems = <MultiActionReminderItem>[];
    final mems = <MultiActionMemoryItem>[];

    DateTime? anchorEventStart;

    for (final clause in clauses) {
      // 1. 提醒子句（如：提前半小时提醒我带合同 / 顺便提醒我带伞）
      if (RegExp(r'提醒我|设个提醒|别忘了').hasMatch(clause)) {
        final remTitle = clause
            .replaceFirst(
              RegExp(r'^(?:顺便|然后|并|并且|再)?(?:提前\s*(?:半小时|\d+\s*(?:分钟|小时)))?(?:提醒我|设个提醒|别忘了)[:：]?'),
              '',
            )
            .trim();
        if (remTitle.isNotEmpty) {
          DateTime? due = anchorEventStart;
          if (anchorEventStart != null) {
            if (clause.contains('提前半小时') || clause.contains('提前30分钟')) {
              due = anchorEventStart.subtract(const Duration(minutes: 30));
            } else {
              final minMatch = RegExp(r'提前\s*(\d+)\s*分钟').firstMatch(clause);
              final hrMatch = RegExp(r'提前\s*(\d+)\s*小时').firstMatch(clause);
              if (minMatch != null) {
                due = anchorEventStart.subtract(
                  Duration(minutes: int.parse(minMatch.group(1)!)),
                );
              } else if (hrMatch != null) {
                due = anchorEventStart.subtract(
                  Duration(hours: int.parse(hrMatch.group(1)!)),
                );
              }
            }
          }
          due ??= _extractDateTime(clause, baseNow);
          rems.add(MultiActionReminderItem(title: remTitle, dueDate: due));
        }
        continue;
      }

      // 2. 记忆/备忘子句（如：顺便记一下他喜欢喝美式咖啡）
      if (RegExp(r'(?:顺便|再)?(?:记一下|记下|记住|备忘)').hasMatch(clause)) {
        final memContent = clause
            .replaceFirst(
              RegExp(r'^(?:顺便|然后|并|并且|再)?(?:帮我)?(?:记一下|记下|记住|备忘)[:：]?'),
              '',
            )
            .trim();
        if (memContent.isNotEmpty) {
          final isPriv = HybridRouter.isPrivacySensitive(memContent);
          final cat = RegExp(r'喜欢|不吃|忌口|偏好|爱喝').hasMatch(memContent)
              ? MemoryCategory.preference
              : MemoryCategory.fact;
          mems.add(
            MultiActionMemoryItem(
              category: cat,
              content: memContent,
              isPrivate: isPriv,
            ),
          );
        }
        continue;
      }

      // 3. 日程子句（包含明确日期/时间 + 活动动词）
      final dt = _extractDateTime(clause, baseNow);
      if (dt != null &&
          RegExp(r'约|开会|会议|吃饭|聚餐|评审|面试|体检|见面|出发|复盘|看牙|活动').hasMatch(clause)) {
        final end = dt.add(const Duration(hours: 1));
        anchorEventStart ??= dt;
        final location = _extractLocation(clause);
        final title = _cleanCalendarTitle(clause);
        final conflicts = _detectConflicts(title, dt, end, existingEvents);
        cals.add(
          MultiActionCalendarItem(
            title: title,
            start: dt,
            end: end,
            location: location,
            conflicts: conflicts,
          ),
        );
      }
    }

    final activeCategories =
        (cals.isNotEmpty ? 1 : 0) +
        (rems.isNotEmpty ? 1 : 0) +
        (mems.isNotEmpty ? 1 : 0);
    if (activeCategories < 2) return null;

    return MultiActionBundleState(
      summary: _buildSummary(cals.length, rems.length, mems.length),
      calendarEvents: cals,
      reminders: rems,
      memories: mems,
    );
  }

  static List<CalendarConflict> _detectConflicts(
    String title,
    DateTime start,
    DateTime end,
    List<CalendarEventItem> existingEvents,
  ) {
    if (existingEvents.isEmpty) return const [];
    final probe = CalendarEventItem(
      eventId: '__bundle_probe__',
      title: title,
      start: start,
      end: end,
    );
    return CalendarConflictDetector.detect([probe, ...existingEvents])
        .conflicts
        .where(
          (c) =>
              c.first.eventId == '__bundle_probe__' ||
              c.second.eventId == '__bundle_probe__',
        )
        .toList(growable: false);
  }

  static DateTime? _extractDateTime(String text, DateTime now) {
    var baseDate = DateTime(now.year, now.month, now.day);
    var hasDay = false;
    if (text.contains('后天')) {
      baseDate = baseDate.add(const Duration(days: 2));
      hasDay = true;
    } else if (text.contains('明天') || text.contains('明早') || text.contains('明晚')) {
      baseDate = baseDate.add(const Duration(days: 1));
      hasDay = true;
    } else if (text.contains('今天') || text.contains('今晚')) {
      hasDay = true;
    } else {
      final wdMatch = RegExp(r'(下周|本周|这周)?(?:周|星期)([一二三四五六日天])').firstMatch(text);
      if (wdMatch != null) {
        const map = {'一': 1, '二': 2, '三': 3, '四': 4, '五': 5, '六': 6, '日': 7, '天': 7};
        final targetWd = map[wdMatch.group(2)!] ?? now.weekday;
        var diff = targetWd - now.weekday;
        if (wdMatch.group(1) == '下周') {
          diff += 7;
        } else if (diff < 0) {
          diff += 7;
        }
        baseDate = baseDate.add(Duration(days: diff));
        hasDay = true;
      }
    }

    int? hour;
    var minute = 0;
    final hmMatch = RegExp(r'(\d{1,2})\s*[:：点时]\s*(\d{1,2}|半)?').firstMatch(text);
    if (hmMatch != null) {
      hour = int.tryParse(hmMatch.group(1)!);
      final minPart = hmMatch.group(2);
      if (minPart == '半') {
        minute = 30;
      } else if (minPart != null && minPart.isNotEmpty) {
        minute = int.tryParse(minPart) ?? 0;
      }
    }
    if (hour == null) return null;
    if (hour < 12 &&
        (text.contains('下午') || text.contains('晚上') || text.contains('明晚') || text.contains('今晚'))) {
      hour += 12;
    }
    if (!hasDay && hour <= now.hour) {
      baseDate = baseDate.add(const Duration(days: 1));
    }
    return DateTime(baseDate.year, baseDate.month, baseDate.day, hour.clamp(0, 23), minute.clamp(0, 59));
  }

  static String? _extractLocation(String clause) {
    final m = RegExp(r'在([\u4e00-\u9fa5A-Za-z0-9]{2,12})').firstMatch(clause);
    return m?.group(1);
  }

  static String _cleanCalendarTitle(String clause) {
    final cleaned = clause
        .replaceFirst(
          RegExp(
            r'^(?:今天|明天|后天|下周|本周|这周|明早|明晚|今晚)?(?:周|星期)?[一二三四五六日天]?(?:上午|下午|晚上|中午)?\d{1,2}\s*[:：点时]\s*(?:\d{1,2}|半)?分?\s*',
          ),
          '',
        )
        .trim();
    return cleaned.isEmpty ? clause : cleaned;
  }

  static MemoryCategory _parseCategory(String? raw) => switch (raw) {
    'residence' => MemoryCategory.residence,
    'preference' => MemoryCategory.preference,
    'habit' => MemoryCategory.habit,
    'contact' => MemoryCategory.contact,
    _ => MemoryCategory.fact,
  };

  static String _buildSummary(int cals, int rems, int mems) {
    final parts = <String>[
      if (cals > 0) '$cals 项日程',
      if (rems > 0) '$rems 条提醒',
      if (mems > 0) '$mems 条记忆',
    ];
    return '已拆解 ${parts.join(' + ')}，可勾选后一键落地';
  }

  static String? _nullIfEmpty(String? v) {
    final t = v?.trim() ?? '';
    return t.isEmpty ? null : t;
  }
}
