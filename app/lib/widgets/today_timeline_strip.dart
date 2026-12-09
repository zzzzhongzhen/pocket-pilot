import 'package:material_ui/material_ui.dart';

import '../models/calendar_event.dart';
import '../services/morning_brief_analyzer.dart';

/// M8b · 首页「可视化今日时间轴驾驶舱」紧凑横向时间块条：
/// - 直观展示今日日程起止时间、标题与地点；
/// - 命中冲突的日程块以红框 + 「撞车」角标突出警示，并提供一键「消冲突」按钮；
/// - 批处理重排落地刷新日历后自动切换为翡翠绿「✓ 0 冲突」状态。
class TodayTimelineStrip extends StatelessWidget {
  const TodayTimelineStrip({
    super.key,
    required this.events,
    required this.conflicts,
    this.onResolveConflicts,
    this.onTapEvent,
  });

  final List<CalendarEventItem> events;
  final List<CalendarConflict> conflicts;
  final VoidCallback? onResolveConflicts;
  final VoidCallback? onTapEvent;

  @override
  Widget build(BuildContext context) {
    if (events.isEmpty) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final sorted = [...events]..sort((a, b) => a.start.compareTo(b.start));
    final conflictIds = <String>{
      for (final c in conflicts) ...[c.first.eventId, c.second.eventId],
    };
    final hasConflicts = conflicts.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 10),
        Row(
          children: [
            Icon(
              Icons.view_timeline_outlined,
              size: 15,
              color: cs.onSurfaceVariant,
            ),
            const SizedBox(width: 5),
            Text(
              '今日时间轴',
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: hasConflicts
                    ? cs.error.withValues(alpha: 0.12)
                    : const Color(0xFFECFDF5),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                hasConflicts ? '${conflicts.length} 处撞车' : '✓ 0 冲突',
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: hasConflicts ? cs.error : const Color(0xFF0F766E),
                ),
              ),
            ),
            const Spacer(),
            if (hasConflicts && onResolveConflicts != null)
              Material(
                color: cs.error,
                borderRadius: BorderRadius.circular(999),
                child: InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: onResolveConflicts,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.auto_fix_high_rounded,
                          size: 12,
                          color: cs.onError,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '一键消冲突',
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontSize: 11,
                            color: cs.onError,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: 60,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: sorted.length,
            separatorBuilder: (_, _) => const SizedBox(width: 8),
            itemBuilder: (context, index) {
              final ev = sorted[index];
              final isConflict = conflictIds.contains(ev.eventId);
              final barColor = isConflict ? cs.error : cs.primary;
              final bgColor = isConflict
                  ? cs.error.withValues(alpha: 0.08)
                  : cs.surfaceContainerHighest.withValues(alpha: 0.45);

              return InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: onTapEvent,
                child: Container(
                  width: 152,
                  padding: const EdgeInsets.fromLTRB(8, 7, 10, 7),
                  decoration: BoxDecoration(
                    color: bgColor,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: isConflict
                          ? cs.error.withValues(alpha: 0.55)
                          : cs.outlineVariant.withValues(alpha: 0.7),
                      width: isConflict ? 1.2 : 1,
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 3.5,
                        height: double.infinity,
                        decoration: BoxDecoration(
                          color: barColor,
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '${_fmtHm(ev.start)}–${_fmtHm(ev.end)}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: barColor,
                                      fontWeight: FontWeight.w700,
                                      fontSize: 10.5,
                                    ),
                                  ),
                                ),
                                if (isConflict)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: cs.error,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      '撞车',
                                      style: TextStyle(
                                        fontSize: 9,
                                        color: cs.onError,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 2),
                            Text(
                              ev.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                fontWeight: FontWeight.w600,
                                color: cs.onSurface,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  static String _fmtHm(DateTime dt) =>
      '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
}
