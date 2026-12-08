import 'package:material_ui/material_ui.dart';

import '../models/chat_message.dart';
import '../services/reschedule_executor.dart';

/// M7b 可视化 Before / After 时间轴批量重排审批卡：
/// - 展示确定性日程校验器验算徽章（0 冲突 / 避开偏好时段）；
/// - 清晰对比每条日程的原时间（删除线）与新时间（高亮）及调整理由；
/// - 支持用户逐条勾选/取消，一次点击「批准并一键重排」触发事务性批量执行（失败自动回滚）。
class RescheduleDiffCard extends StatefulWidget {
  const RescheduleDiffCard({
    super.key,
    required this.approval,
    required this.onApprove,
    required this.onCancel,
  });

  final PendingApprovalState approval;
  final void Function(Set<String> selectedOpIds) onApprove;
  final VoidCallback onCancel;

  @override
  State<RescheduleDiffCard> createState() => _RescheduleDiffCardState();
}

class _RescheduleDiffCardState extends State<RescheduleDiffCard> {
  late Set<String> _selectedIds;
  late ReschedulePlanPayload _plan;

  @override
  void initState() {
    super.initState();
    _plan = ReschedulePlanPayload.fromArgs(widget.approval.event.args);
    _selectedIds = _plan.operations.map((e) => e.opId).toSet();
  }

  @override
  void didUpdateWidget(covariant RescheduleDiffCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.approval.event.actionId != widget.approval.event.actionId) {
      _plan = ReschedulePlanPayload.fromArgs(widget.approval.event.args);
      _selectedIds = _plan.operations.map((e) => e.opId).toSet();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final decision = widget.approval.decision;
    final isPending = decision == ApprovalDecisionStatus.pending;
    final report = _plan.verifyReport;

    final headerColor = report.passed
        ? const Color(0xFF0F766E)
        : const Color(0xFFB45309);
    final headerBg = report.passed
        ? const Color(0xFFECFDF5)
        : const Color(0xFFFFFBEB);

    return Container(
      margin: const EdgeInsets.only(top: 10),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: cs.primary.withValues(alpha: 0.25),
          width: 1.2,
        ),
        boxShadow: [
          BoxShadow(
            color: cs.primary.withValues(alpha: 0.06),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 头部：方案概览 + 确定性校验徽章
          Container(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            decoration: BoxDecoration(
              color: theme.brightness == Brightness.dark
                  ? headerColor.withValues(alpha: 0.16)
                  : headerBg,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(15),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      report.passed
                          ? Icons.verified_rounded
                          : Icons.warning_amber_rounded,
                      size: 18,
                      color: headerColor,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '智能重排方案（Before / After）',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: headerColor,
                        ),
                      ),
                    ),
                  ],
                ),
                if (_plan.summary.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    _plan.summary,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
                if (report.badges.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final badge in report.badges)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: cs.surface.withValues(alpha: 0.9),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: headerColor.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Text(
                            badge,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: headerColor,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),

          // 变更项时间轴 Diff 列表
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
            child: Column(
              children: [
                for (var i = 0; i < _plan.operations.length; i++)
                  _buildOperationRow(
                    context,
                    _plan.operations[i],
                    isPending: isPending,
                    isLast: i == _plan.operations.length - 1,
                  ),
              ],
            ),
          ),

          // 底部动作区 / 回执区
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
            child: switch (decision) {
              ApprovalDecisionStatus.pending => Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: widget.onCancel,
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: FilledButton.icon(
                      onPressed: _selectedIds.isEmpty
                          ? null
                          : () => widget.onApprove(Set.of(_selectedIds)),
                      icon: const Icon(Icons.auto_fix_high_rounded, size: 17),
                      label: Text('批准并一键重排 (${_selectedIds.length}项)'),
                    ),
                  ),
                ],
              ),
              ApprovalDecisionStatus.executing => const Padding(
                padding: EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 8),
                    Text('正在事务性批量写入系统日历…'),
                  ],
                ),
              ),
              ApprovalDecisionStatus.approved => Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFFECFDF5),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.check_circle_rounded,
                      size: 16,
                      color: Color(0xFF0F766E),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        widget.approval.executionSummary ?? '已批准并完成批量重排',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: const Color(0xFF0F766E),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              ApprovalDecisionStatus.cancelled => Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.cancel_outlined,
                      size: 16,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        widget.approval.executionSummary ?? '已取消本次重排，原日程保持不变',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            },
          ),
        ],
      ),
    );
  }

  Widget _buildOperationRow(
    BuildContext context,
    RescheduleOperation op, {
    required bool isPending,
    required bool isLast,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final checked = _selectedIds.contains(op.opId);

    final (typeLabel, typeColor) = switch (op.opType) {
      'move_event' => ('移动日程', cs.primary),
      'create_event' => ('新增日程', const Color(0xFF0F766E)),
      'reschedule_reminder' => ('调整提醒', const Color(0xFFD97706)),
      _ => ('变更', cs.primary),
    };

    final beforeRange = _formatRange(op.beforeStartIso, op.beforeEndIso);
    final afterRange = _formatRange(op.afterStartIso, op.afterEndIso);

    return GestureDetector(
      onTap: isPending
          ? () {
              setState(() {
                if (checked) {
                  _selectedIds.remove(op.opId);
                } else {
                  _selectedIds.add(op.opId);
                }
              });
            }
          : null,
      child: Container(
        margin: EdgeInsets.only(bottom: isLast ? 0 : 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: checked
              ? cs.surfaceContainerLowest
              : cs.surfaceContainerHighest.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: checked
                ? cs.outlineVariant.withValues(alpha: 0.7)
                : cs.outlineVariant.withValues(alpha: 0.3),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 24,
              height: 24,
              child: Checkbox(
                value: checked,
                onChanged: isPending
                    ? (val) {
                        setState(() {
                          if (val == true) {
                            _selectedIds.add(op.opId);
                          } else {
                            _selectedIds.remove(op.opId);
                          }
                        });
                      }
                    : null,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: typeColor.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          typeLabel,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: typeColor,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          op.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            decoration: checked
                                ? null
                                : TextDecoration.lineThrough,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (beforeRange.isNotEmpty) ...[
                        Text(
                          beforeRange,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                            decoration: TextDecoration.lineThrough,
                          ),
                        ),
                        Icon(
                          Icons.arrow_forward_rounded,
                          size: 13,
                          color: cs.primary,
                        ),
                      ],
                      if (afterRange.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: cs.primary.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            afterRange,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.primary,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (op.reason.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      op.reason,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _formatRange(String startIso, String endIso) {
    final s = DateTime.tryParse(startIso);
    if (s == null) return '';
    final e = DateTime.tryParse(endIso);
    String pad(int n) => n.toString().padLeft(2, '0');
    final datePart = '${pad(s.month)}/${pad(s.day)}';
    final startHm = '${pad(s.hour)}:${pad(s.minute)}';
    if (e == null) return '$datePart $startHm';
    final endHm = '${pad(e.hour)}:${pad(e.minute)}';
    return '$datePart $startHm–$endHm';
  }
}
