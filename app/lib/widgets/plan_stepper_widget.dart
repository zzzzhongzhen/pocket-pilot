import 'package:material_ui/material_ui.dart';

import '../models/chat_event.dart';

/// M7c · 实时可折叠「AI 规划与端云轨迹」步骤条：
/// - 默认收起为 1 行优雅进度摘要，消费级清爽无噪音；
/// - 点击展开可向面试官/用户直观展示每一步的执行域（端侧隐私 / 云端规划 / 确定性验算 / 人工审批）与耗时。
class PlanStepperWidget extends StatefulWidget {
  const PlanStepperWidget({
    super.key,
    required this.steps,
    this.goal,
    this.initiallyExpanded = false,
  });

  final List<AgentPlanStep> steps;
  final String? goal;
  final bool initiallyExpanded;

  @override
  State<PlanStepperWidget> createState() => _PlanStepperWidgetState();
}

class _PlanStepperWidgetState extends State<PlanStepperWidget> {
  late bool _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.initiallyExpanded;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.steps.isEmpty) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final doneCount = widget.steps.where((s) => s.status == 'done').length;
    final runningStep = widget.steps
        .where((s) => s.status == 'running')
        .firstOrNull;
    final hasFailed = widget.steps.any((s) => s.status == 'failed');

    final summaryText = runningStep != null
        ? runningStep.title
        : (hasFailed
              ? '规划已停止（完成 $doneCount/${widget.steps.length} 步）'
              : '已完成 $doneCount/${widget.steps.length} 步自主规划与校验');

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Row(
                children: [
                  _statusDot(
                    context,
                    runningStep != null
                        ? 'running'
                        : (hasFailed ? 'failed' : 'done'),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      summaryText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                  Text(
                    _expanded ? '收起轨迹' : '查看轨迹',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    _expanded
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 16,
                    color: cs.primary,
                  ),
                ],
              ),
            ),
          ),
          if (_expanded) ...[
            Divider(height: 1, color: cs.outlineVariant.withValues(alpha: 0.5)),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
              child: Column(
                children: [
                  for (var i = 0; i < widget.steps.length; i++)
                    _buildStepRow(
                      context,
                      widget.steps[i],
                      isLast: i == widget.steps.length - 1,
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStepRow(
    BuildContext context,
    AgentPlanStep step, {
    required bool isLast,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final (domainLabel, domainColor) = switch (step.domain) {
      'edge' => ('端侧隐私', const Color(0xFF0F766E)),
      'verify' => ('确定性验算', const Color(0xFF4F46E5)),
      'approval' => ('人工审批', const Color(0xFFD97706)),
      _ => ('云端规划', const Color(0xFF2563EB)),
    };

    return Padding(
      padding: EdgeInsets.only(bottom: isLast ? 0 : 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: _statusDot(context, step.status),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      step.title,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: domainColor.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        domainLabel,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontSize: 10.5,
                          color: domainColor,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (step.latencyMs != null)
                      Text(
                        '${step.latencyMs}ms',
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontSize: 10.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
                if (step.detail.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    step.detail,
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
    );
  }

  Widget _statusDot(BuildContext context, String status) {
    final cs = Theme.of(context).colorScheme;
    return switch (status) {
      'done' => const Icon(
        Icons.check_circle_rounded,
        size: 15,
        color: Color(0xFF0F766E),
      ),
      'running' => Icon(
        Icons.radio_button_checked_rounded,
        size: 15,
        color: cs.primary,
      ),
      'failed' => const Icon(
        Icons.error_outline_rounded,
        size: 15,
        color: Color(0xFFD97706),
      ),
      _ => Icon(
        Icons.radio_button_unchecked_rounded,
        size: 15,
        color: cs.outline,
      ),
    };
  }
}
