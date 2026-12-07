import '../models/calendar_event.dart';
import '../models/reminder_item.dart';

/// 精确日程撞车记录（固定区间重叠算法计算，绝不由 LLM 猜测）。
class CalendarConflict {
  const CalendarConflict({
    required this.first,
    required this.second,
    required this.overlapMinutes,
  });

  final CalendarEventItem first;
  final CalendarEventItem second;
  final int overlapMinutes;
}

/// 背靠背紧邻提示（无重叠，但间隔 <= 15 分钟）。
class TightTransition {
  const TightTransition({
    required this.first,
    required this.second,
    required this.gapMinutes,
  });

  final CalendarEventItem first;
  final CalendarEventItem second;
  final int gapMinutes;
}

class ConflictDetectionResult {
  const ConflictDetectionResult({
    required this.conflicts,
    required this.tightTransitions,
  });

  final List<CalendarConflict> conflicts;
  final List<TightTransition> tightTransitions;
}

/// M4e 确定性会议撞车检测器：
/// - 严格判定 `a.start < b.end && b.start < a.end` 且 `overlapMinutes > 0`；
/// - `10:00-11:00` 与 `11:00-12:00` 首尾相接（重叠 0 分钟）绝不算撞车；
/// - 全天事件不参与小时级撞车判定。
class CalendarConflictDetector {
  const CalendarConflictDetector._();

  static ConflictDetectionResult detect(
    List<CalendarEventItem> events, {
    int tightGapThresholdMinutes = 15,
  }) {
    final timed = events
        .where((e) => !e.isAllDay && e.end.isAfter(e.start))
        .toList()
      ..sort((a, b) {
        final cmp = a.start.compareTo(b.start);
        return cmp != 0 ? cmp : a.end.compareTo(b.end);
      });

    final conflicts = <CalendarConflict>[];
    final tight = <TightTransition>[];

    for (var i = 0; i < timed.length; i++) {
      final a = timed[i];
      for (var j = i + 1; j < timed.length; j++) {
        final b = timed[j];
        if (b.start.isBefore(a.end)) {
          final overlapEnd = a.end.isBefore(b.end) ? a.end : b.end;
          final overlapMins = overlapEnd.difference(b.start).inMinutes;
          if (overlapMins > 0) {
            conflicts.add(
              CalendarConflict(first: a, second: b, overlapMinutes: overlapMins),
            );
          }
        } else {
          // 仅对紧邻的下一场检查背靠背间隙
          if (j == i + 1) {
            final gapMins = b.start.difference(a.end).inMinutes;
            if (gapMins >= 0 && gapMins <= tightGapThresholdMinutes) {
              tight.add(
                TightTransition(first: a, second: b, gapMinutes: gapMins),
              );
            }
          }
          break;
        }
      }
    }

    return ConflictDetectionResult(
      conflicts: conflicts,
      tightTransitions: tight,
    );
  }
}

/// 每日结构化气象指标快照。
class DailyWeatherSnapshot {
  const DailyWeatherSnapshot({
    required this.city,
    required this.date,
    required this.currentTempC,
    required this.tempMinC,
    required this.tempMaxC,
    required this.weatherCode,
    required this.precipitationProbabilityMax,
    required this.precipitationSumMm,
    this.windSpeedKmh = 0.0,
  });

  final String city;
  final String date;
  final double currentTempC;
  final double tempMinC;
  final double tempMaxC;
  final int weatherCode;
  final int precipitationProbabilityMax;
  final double precipitationSumMm;
  final double windSpeedKmh;

  static DailyWeatherSnapshot fromJson(Map<String, dynamic> json) {
    return DailyWeatherSnapshot(
      city: json['city']?.toString() ?? '深圳',
      date: json['date']?.toString() ?? '',
      currentTempC: (json['current_temp_c'] as num?)?.toDouble() ?? 20.0,
      tempMinC: (json['temp_min_c'] as num?)?.toDouble() ?? 18.0,
      tempMaxC: (json['temp_max_c'] as num?)?.toDouble() ?? 24.0,
      weatherCode: (json['weather_code'] as num?)?.toInt() ?? 0,
      precipitationProbabilityMax:
          (json['precipitation_probability_max'] as num?)?.toInt() ?? 0,
      precipitationSumMm:
          (json['precipitation_sum_mm'] as num?)?.toDouble() ?? 0.0,
      windSpeedKmh: (json['wind_speed_kmh'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

/// 确定性带伞与穿衣建议。
class WeatherAdvisory {
  const WeatherAdvisory({
    required this.city,
    required this.needUmbrella,
    required this.reason,
    required this.tempMinC,
    required this.tempMaxC,
    required this.clothingTip,
  });

  final String city;
  final bool needUmbrella;
  final String reason;
  final double tempMinC;
  final double tempMaxC;
  final String clothingTip;
}

/// M4e 确定性带伞规则引擎（固定阈值判定，不受 LLM 波动影响）。
class WeatherAdvisoryRule {
  const WeatherAdvisoryRule._();

  static const Set<int> rainOrStormWmoCodes = {
    51, 53, 55, 56, 57, // 毛毛雨/冻雨
    61, 63, 65, 66, 67, // 雨
    71, 73, 75, 77,     // 雪
    80, 81, 82, 85, 86, // 阵雨/阵雪
    95, 96, 99,         // 雷暴
  };

  static WeatherAdvisory evaluate(DailyWeatherSnapshot weather) {
    final byCode = rainOrStormWmoCodes.contains(weather.weatherCode);
    final byProb = weather.precipitationProbabilityMax >= 40;
    final bySum = weather.precipitationSumMm >= 0.5;
    final needUmbrella = byCode || byProb || bySum;

    final reason = needUmbrella
        ? '降水概率 ${weather.precipitationProbabilityMax}%，预计降水 ${weather.precipitationSumMm.toStringAsFixed(1)}mm，建议带伞'
        : '降水概率 ${weather.precipitationProbabilityMax}%，预计无需带伞';

    final spread = weather.tempMaxC - weather.tempMinC;
    final clothingTip = weather.tempMinC <= 12
        ? '气温偏凉，建议外套保暖'
        : (spread >= 8 ? '昼夜温差较大，建议叠穿方便增减' : '气温舒适，常规着装即可');

    return WeatherAdvisory(
      city: weather.city,
      needUmbrella: needUmbrella,
      reason: reason,
      tempMinC: weather.tempMinC,
      tempMaxC: weather.tempMaxC,
      clothingTip: clothingTip,
    );
  }
}

/// 晨间简报完整结构化报告（所有事实与排雷结果由确定性代码生成，无日程绝不编造）。
class MorningBriefReport {
  const MorningBriefReport({
    required this.date,
    required this.events,
    required this.conflicts,
    required this.tightTransitions,
    required this.weatherAdvisory,
    this.weatherUnavailableReason,
    required this.pendingNotesCount,
    required this.calendarGranted,
    required this.summaryText,
    this.overdueReminders = const [],
    this.pendingReminders = const [],
  });

  final DateTime date;
  final List<CalendarEventItem> events;
  final List<CalendarConflict> conflicts;
  final List<TightTransition> tightTransitions;
  final WeatherAdvisory? weatherAdvisory;
  final String? weatherUnavailableReason;
  final int pendingNotesCount;
  final bool calendarGranted;
  final String summaryText;
  final List<ReminderItem> overdueReminders;
  final List<ReminderItem> pendingReminders;

  MorningBriefReport copyWith({
    List<ReminderItem>? overdueReminders,
    List<ReminderItem>? pendingReminders,
  }) {
    return MorningBriefReport(
      date: date,
      events: events,
      conflicts: conflicts,
      tightTransitions: tightTransitions,
      weatherAdvisory: weatherAdvisory,
      weatherUnavailableReason: weatherUnavailableReason,
      pendingNotesCount: pendingNotesCount,
      calendarGranted: calendarGranted,
      summaryText: summaryText,
      overdueReminders: overdueReminders ?? this.overdueReminders,
      pendingReminders: pendingReminders ?? this.pendingReminders,
    );
  }
}

class MorningBriefAnalyzer {
  const MorningBriefAnalyzer._();

  static MorningBriefReport analyze({
    required DateTime date,
    required List<CalendarEventItem> events,
    required DailyWeatherSnapshot? weather,
    String? weatherUnavailableReason,
    required int pendingNotesCount,
    bool calendarGranted = true,
    List<ReminderItem> overdueReminders = const [],
    List<ReminderItem> pendingReminders = const [],
  }) {
    final sorted = List<CalendarEventItem>.from(events)
      ..sort((a, b) => a.start.compareTo(b.start));
    final detection = CalendarConflictDetector.detect(sorted);
    final advisory = weather != null ? WeatherAdvisoryRule.evaluate(weather) : null;
    final fallbackWeatherNote =
        weatherUnavailableReason ?? '离线暂无法获取天气';

    final buf = StringBuffer();
    if (!calendarGranted) {
      buf.write('尚未获取系统日历权限，无法读取今日日程；');
    } else if (sorted.isEmpty) {
      // 硬性防幻觉边界：无日程时如实汇报，严禁编造任何会议或时间点
      buf.write('今日暂无安排的日程，时间比较充裕。');
    } else {
      buf.write('今日共有 ${sorted.length} 项系统日程');
      if (detection.conflicts.isNotEmpty) {
        buf.write('，有 ${detection.conflicts.length} 处时间冲突，请优先协调改期。');
      } else {
        buf.write('，各项时间无冲突。');
      }
    }

    if (advisory != null) {
      buf.write(
        ' ${advisory.city} ${advisory.tempMinC.toStringAsFixed(0)}–'
        '${advisory.tempMaxC.toStringAsFixed(0)}°C，'
        '${advisory.needUmbrella ? '出门请备雨具' : '出行天气良好'}。',
      );
    } else {
      buf.write(' $fallbackWeatherNote。');
    }

    if (overdueReminders.isNotEmpty) {
      buf.write(' 还有 ${overdueReminders.length} 条已过期提醒待处理，可直接在下方一键顺延或完成。');
    }

    if (pendingNotesCount > 0) {
      buf.write(' 本地还有 $pendingNotesCount 条私人备忘可按需复核。');
    }

    return MorningBriefReport(
      date: date,
      events: sorted,
      conflicts: detection.conflicts,
      tightTransitions: detection.tightTransitions,
      weatherAdvisory: advisory,
      weatherUnavailableReason: advisory == null ? fallbackWeatherNote : null,
      pendingNotesCount: pendingNotesCount,
      calendarGranted: calendarGranted,
      summaryText: buf.toString().trim(),
      overdueReminders: overdueReminders,
      pendingReminders: pendingReminders,
    );
  }
}
