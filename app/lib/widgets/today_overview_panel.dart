import 'package:material_ui/material_ui.dart';

import '../models/calendar_event.dart';
import '../models/local_model_info.dart';
import '../services/morning_brief_analyzer.dart';
import 'pilot_avatar_widget.dart';
import 'today_timeline_strip.dart';

/// M6a · 首页实时「今日总览台」：
/// 打开首页即呈现高清动态 AI 管家形象、个性化问候与「日程 / 待办提醒 / 天气」三联概览；
/// 支持对话开始后一键折叠为单行轻量状态条，既有用又不占屏。
class TodayOverviewPanel extends StatelessWidget {
  const TodayOverviewPanel({
    super.key,
    required this.mode,
    required this.mood,
    required this.speechLevel,
    required this.todayEvents,
    required this.conflicts,
    required this.pendingReminderCount,
    required this.overdueReminderCount,
    required this.weather,
    required this.collapsed,
    required this.onToggleCollapse,
    required this.onTapBrief,
    required this.onTapSchedule,
    required this.onTapReminders,
    this.onResolveConflicts,
  });

  final InferenceMode mode;
  final PilotAvatarMood mood;
  final double speechLevel;
  final List<CalendarEventItem> todayEvents;
  final List<CalendarConflict> conflicts;
  final int pendingReminderCount;
  final int overdueReminderCount;
  final DailyWeatherSnapshot? weather;
  final bool collapsed;
  final VoidCallback onToggleCollapse;
  final VoidCallback onTapBrief;
  final VoidCallback onTapSchedule;
  final VoidCallback onTapReminders;
  final VoidCallback? onResolveConflicts;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final alertCount = conflicts.length + overdueReminderCount;
    final effectiveMood = mood == PilotAvatarMood.idle && alertCount > 0
        ? PilotAvatarMood.alert
        : mood;

    final weatherAdvisory = weather == null
        ? null
        : WeatherAdvisoryRule.evaluate(weather!);

    if (collapsed) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
        child: Material(
          color: colors.surface,
          borderRadius: BorderRadius.circular(16),
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: onToggleCollapse,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: colors.outlineVariant),
              ),
              child: Row(
                children: [
                  PilotAvatarWidget(
                    mood: effectiveMood,
                    size: 34,
                    speechLevel: speechLevel,
                    alertCount: alertCount,
                    onTap: onToggleCollapse,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _buildCompactSummary(weatherAdvisory),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 18,
                    color: colors.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final nextEvent = _findNextEvent(todayEvents);
    final scheduleTitle = conflicts.isNotEmpty
        ? '${conflicts.length} 处日程撞车'
        : todayEvents.isEmpty
        ? '今日无日程'
        : '今日 ${todayEvents.length} 场';
    final scheduleSub = nextEvent == null
        ? '点击查看近 7 天安排'
        : '下一场 ${_fmtHm(nextEvent.start)} ${nextEvent.title}';

    final reminderTitle = overdueReminderCount > 0
        ? '$overdueReminderCount 条已过期'
        : pendingReminderCount == 0
        ? '待办已清空'
        : '$pendingReminderCount 条待办';
    final reminderSub = pendingReminderCount == 0
        ? '随时随口记新提醒'
        : '点击查看与勾选完成';

    final weatherTitle = weather == null
        ? (mode == InferenceMode.localOnly ? '纯本地模式' : '天气加载中')
        : '${weather!.currentTempC.toStringAsFixed(0)}°C · ${weather!.tempMinC.toStringAsFixed(0)}~${weather!.tempMaxC.toStringAsFixed(0)}°';
    final weatherSub = weatherAdvisory != null
        ? (weatherAdvisory.needUmbrella ? '降水偏高 · 记得带伞' : '出行清爽 · 无需带伞')
        : (mode == InferenceMode.localOnly ? '不联网查天气' : '点击生成今日排雷简报');

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: colors.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: colors.outlineVariant),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                PilotAvatarWidget(
                  mood: effectiveMood,
                  size: 62,
                  speechLevel: speechLevel,
                  alertCount: alertCount,
                  onTap: onTapBrief,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _buildGreetingTitle(),
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          InkWell(
                            borderRadius: BorderRadius.circular(999),
                            onTap: onToggleCollapse,
                            child: Padding(
                              padding: const EdgeInsets.all(4),
                              child: Icon(
                                Icons.keyboard_arrow_up_rounded,
                                size: 18,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        _buildGreetingSubtitle(weatherAdvisory),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                          height: 1.38,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: _OverviewMetricTile(
                    icon: conflicts.isNotEmpty
                        ? Icons.warning_amber_rounded
                        : Icons.event_available_outlined,
                    accentColor: conflicts.isNotEmpty
                        ? colors.error
                        : colors.primary,
                    label: scheduleTitle,
                    subtitle: scheduleSub,
                    onTap: onTapSchedule,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _OverviewMetricTile(
                    icon: Icons.check_circle_outline_rounded,
                    accentColor: overdueReminderCount > 0
                        ? const Color(0xFFD97706)
                        : const Color(0xFF0D9488),
                    label: reminderTitle,
                    subtitle: reminderSub,
                    onTap: onTapReminders,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _OverviewMetricTile(
                    icon: weatherAdvisory?.needUmbrella == true
                        ? Icons.umbrella_outlined
                        : Icons.wb_sunny_outlined,
                    accentColor: weatherAdvisory?.needUmbrella == true
                        ? const Color(0xFF2563EB)
                        : const Color(0xFFEA580C),
                    label: weatherTitle,
                    subtitle: weatherSub,
                    onTap: onTapBrief,
                  ),
                ),
              ],
            ),
            if (todayEvents.isNotEmpty)
              TodayTimelineStrip(
                events: todayEvents,
                conflicts: conflicts,
                onResolveConflicts: onResolveConflicts,
                onTapEvent: onTapSchedule,
              ),
          ],
        ),
      ),
    );
  }

  String _buildGreetingTitle() {
    final hour = DateTime.now().hour;
    if (hour < 6) return '夜深了，我是你的行动管家';
    if (hour < 12) return '早安，今日行动总览已就绪';
    if (hour < 18) return '下午好，帮你盯紧今天安排';
    return '晚上好，来看看今日与明日安排';
  }

  String _buildGreetingSubtitle(WeatherAdvisory? advisory) {
    final parts = <String>[];
    if (conflicts.isNotEmpty) {
      parts.add('发现 ${conflicts.length} 处日程撞车需优先处理');
    } else if (todayEvents.isNotEmpty) {
      parts.add('今天有 ${todayEvents.length} 场日程');
    } else {
      parts.add('今天日程比较轻松');
    }
    if (overdueReminderCount > 0) {
      parts.add('$overdueReminderCount 条过期提醒待处理');
    } else if (pendingReminderCount > 0) {
      parts.add('$pendingReminderCount 条待办提醒');
    }
    if (advisory != null && advisory.needUmbrella) {
      parts.add('出门记得带伞');
    }
    return parts.join(' · ');
  }

  String _buildCompactSummary(WeatherAdvisory? advisory) {
    final segs = <String>[
      conflicts.isNotEmpty
          ? '⚠️ ${conflicts.length} 处冲突'
          : '日程 ${todayEvents.length} 场',
      '提醒 $pendingReminderCount 条',
      if (weather != null)
        '${weather!.currentTempC.toStringAsFixed(0)}°C'
            '${advisory?.needUmbrella == true ? ' · 带伞' : ''}',
    ];
    return segs.join(' · ');
  }

  CalendarEventItem? _findNextEvent(List<CalendarEventItem> list) {
    if (list.isEmpty) return null;
    final now = DateTime.now();
    for (final e in list) {
      if (e.end.isAfter(now)) return e;
    }
    return list.first;
  }

  String _fmtHm(DateTime dt) =>
      '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
}

class _OverviewMetricTile extends StatelessWidget {
  const _OverviewMetricTile({
    required this.icon,
    required this.accentColor,
    required this.label,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final Color accentColor;
  final String label;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      color: colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: colors.outlineVariant.withValues(alpha: 0.7),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 16, color: accentColor),
              const SizedBox(height: 6),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 10.5,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
