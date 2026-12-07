import '../models/calendar_event.dart';

/// 脱敏后的单个空闲时间段（仅包含起止时间与时长，结构上严禁出现标题/地点/备注）。
class FreeTimeSlot {
  const FreeTimeSlot({
    required this.start,
    required this.end,
    required this.durationMinutes,
  });

  final DateTime start;
  final DateTime end;
  final int durationMinutes;

  Map<String, Object> toSanitizedJson() => {
    'start_iso': start.toIso8601String(),
    'end_iso': end.toIso8601String(),
    'duration_minutes': durationMinutes,
  };
}

/// 本地日历空闲时段脱敏报告。
class FreeSlotReport {
  const FreeSlotReport({
    required this.timezone,
    required this.busyEventCount,
    required this.freeSlots,
  });

  final String timezone;
  final int busyEventCount;
  final List<FreeTimeSlot> freeSlots;

  /// 输出严格白名单 JSON，物理杜绝任何日程标题、地点或备注出端。
  Map<String, Object> toSanitizedJson() => {
    'timezone': timezone,
    'busy_event_count': busyEventCount,
    'free_slots': [for (final s in freeSlots) s.toSanitizedJson()],
  };
}

/// M4b 本地空闲时段脱敏计算器：
/// 将原生日历事件按天裁剪到可约窗口、合并重叠忙碌区间并求补集。
class FreeSlotCalculator {
  const FreeSlotCalculator._();

  static FreeSlotReport compute({
    required List<CalendarEventItem> events,
    required DateTime startDate,
    required DateTime endDate,
    int windowStartHour = 9,
    int windowStartMinute = 0,
    int windowEndHour = 21,
    int windowEndMinute = 0,
    int minDurationMinutes = 30,
    String timezone = 'Asia/Shanghai',
  }) {
    final normalizedStart = DateTime(startDate.year, startDate.month, startDate.day);
    final normalizedEnd = DateTime(endDate.year, endDate.month, endDate.day);
    if (normalizedEnd.isBefore(normalizedStart)) {
      return FreeSlotReport(
        timezone: timezone,
        busyEventCount: 0,
        freeSlots: const [],
      );
    }

    // 全天事件（如节假日/生日）不阻塞具体小时段，仅统计非全天忙碌事件
    final timedEvents = events
        .where((e) => !e.isAllDay && e.end.isAfter(e.start))
        .toList();

    final freeSlots = <FreeTimeSlot>[];
    var busyCountInRange = 0;

    for (
      var day = normalizedStart;
      !day.isAfter(normalizedEnd);
      day = day.add(const Duration(days: 1))
    ) {
      final winStart = DateTime(
        day.year,
        day.month,
        day.day,
        windowStartHour,
        windowStartMinute,
      );
      final winEnd = DateTime(
        day.year,
        day.month,
        day.day,
        windowEndHour,
        windowEndMinute,
      );
      if (!winEnd.isAfter(winStart)) continue;

      final clipped = <({DateTime start, DateTime end})>[];
      for (final e in timedEvents) {
        if (!e.end.isAfter(winStart) || !e.start.isBefore(winEnd)) {
          continue;
        }
        busyCountInRange += 1;
        final s = e.start.isBefore(winStart) ? winStart : e.start;
        final end = e.end.isAfter(winEnd) ? winEnd : e.end;
        if (end.isAfter(s)) {
          clipped.add((start: s, end: end));
        }
      }

      clipped.sort((a, b) => a.start.compareTo(b.start));

      // 合并重叠或首尾相接的忙碌区间
      final merged = <({DateTime start, DateTime end})>[];
      for (final interval in clipped) {
        if (merged.isEmpty || interval.start.isAfter(merged.last.end)) {
          merged.add(interval);
        } else if (interval.end.isAfter(merged.last.end)) {
          merged[merged.length - 1] = (
            start: merged.last.start,
            end: interval.end,
          );
        }
      }

      // 求可约窗口内的补集得到空闲段
      var cursor = winStart;
      for (final busy in merged) {
        if (busy.start.isAfter(cursor)) {
          final mins = busy.start.difference(cursor).inMinutes;
          if (mins >= minDurationMinutes) {
            freeSlots.add(
              FreeTimeSlot(start: cursor, end: busy.start, durationMinutes: mins),
            );
          }
        }
        if (busy.end.isAfter(cursor)) {
          cursor = busy.end;
        }
      }
      if (winEnd.isAfter(cursor)) {
        final mins = winEnd.difference(cursor).inMinutes;
        if (mins >= minDurationMinutes) {
          freeSlots.add(
            FreeTimeSlot(start: cursor, end: winEnd, durationMinutes: mins),
          );
        }
      }
    }

    return FreeSlotReport(
      timezone: timezone,
      busyEventCount: busyCountInRange,
      freeSlots: freeSlots,
    );
  }
}
