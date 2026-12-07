import 'package:material_ui/material_ui.dart';

import '../services/multi_action_parser.dart';

/// M6c · 一句话多意图组合行动卡（同时勾选写入系统日历 + 系统提醒事项 + 本地长期记忆）。
class MultiActionBundleCard extends StatelessWidget {
  const MultiActionBundleCard({
    super.key,
    required this.bundle,
    required this.onToggleCalendar,
    required this.onToggleReminder,
    required this.onToggleMemory,
    required this.onExecuteAll,
  });

  final MultiActionBundleState bundle;
  final void Function(int index, bool selected) onToggleCalendar;
  final void Function(int index, bool selected) onToggleReminder;
  final void Function(int index, bool selected) onToggleMemory;
  final VoidCallback onExecuteAll;

  static String _fmtDateTime(DateTime dt) {
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$m/$d $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.primary.withValues(alpha: 0.32)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.layers_rounded, size: 16, color: colors.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  bundle.summary,
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: colors.onSurface,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (var i = 0; i < bundle.calendarEvents.length; i++)
            _buildCalendarRow(context, i, bundle.calendarEvents[i]),
          for (var i = 0; i < bundle.reminders.length; i++)
            _buildReminderRow(context, i, bundle.reminders[i]),
          for (var i = 0; i < bundle.memories.length; i++)
            _buildMemoryRow(context, i, bundle.memories[i]),
          if (bundle.feedbackMessage != null) ...[
            const SizedBox(height: 6),
            Text(
              bundle.feedbackMessage!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.error,
              ),
            ),
          ],
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: bundle.allSelectedSaved
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.check_circle_rounded,
                        size: 16,
                        color: colors.primary,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '已全部落地到系统与本地库',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: colors.primary,
                        ),
                      ),
                    ],
                  )
                : FilledButton.icon(
                    onPressed: bundle.isExecuting ? null : onExecuteAll,
                    icon: bundle.isExecuting
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.bolt_rounded, size: 17),
                    label: Text(bundle.isExecuting ? '正在落地…' : '一键全部落地'),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildCalendarRow(
    BuildContext context,
    int index,
    MultiActionCalendarItem item,
  ) {
    final colors = Theme.of(context).colorScheme;
    final hasConflict = item.conflicts.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 24,
            height: 24,
            child: Checkbox(
              value: item.selected,
              onChanged: item.isSaved
                  ? null
                  : (v) => onToggleCalendar(index, v ?? true),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '📅 日程 · ${item.title}',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  '${_fmtDateTime(item.start)}–${item.end.hour.toString().padLeft(2, '0')}:${item.end.minute.toString().padLeft(2, '0')}'
                  '${item.location != null ? ' · ${item.location}' : ''}',
                  style: TextStyle(fontSize: 11.5, color: colors.onSurfaceVariant),
                ),
                if (hasConflict)
                  Text(
                    '⚠️ 与已有日程「${item.conflicts.first.second.title}」重叠 ${item.conflicts.first.overlapMinutes} 分钟',
                    style: TextStyle(
                      fontSize: 11,
                      color: colors.error,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
              ],
            ),
          ),
          if (item.isSaved)
            Icon(Icons.check_circle, size: 16, color: colors.primary),
        ],
      ),
    );
  }

  Widget _buildReminderRow(
    BuildContext context,
    int index,
    MultiActionReminderItem item,
  ) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 24,
            height: 24,
            child: Checkbox(
              value: item.selected,
              onChanged: item.isSaved
                  ? null
                  : (v) => onToggleReminder(index, v ?? true),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '🔔 提醒 · ${item.title}',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (item.dueDate != null)
                  Text(
                    '提醒时间：${_fmtDateTime(item.dueDate!)}',
                    style: TextStyle(fontSize: 11.5, color: colors.onSurfaceVariant),
                  ),
              ],
            ),
          ),
          if (item.isSaved)
            Icon(Icons.check_circle, size: 16, color: colors.primary),
        ],
      ),
    );
  }

  Widget _buildMemoryRow(
    BuildContext context,
    int index,
    MultiActionMemoryItem item,
  ) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 24,
            height: 24,
            child: Checkbox(
              value: item.selected,
              onChanged: item.isSaved
                  ? null
                  : (v) => onToggleMemory(index, v ?? true),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '🧠 ${item.isPrivate ? '私密记忆（仅存本地）' : '长期记忆'} · ${item.content}',
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
          if (item.isSaved)
            Icon(Icons.check_circle, size: 16, color: colors.primary),
        ],
      ),
    );
  }
}
