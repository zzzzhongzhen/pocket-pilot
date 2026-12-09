import 'package:material_ui/material_ui.dart';

/// M9c · 经云端 LangGraph 确定性财务校验通过后的消费/出行审批落地卡（Google App 纯白风格）。
class BudgetActionPlanCard extends StatefulWidget {
  const BudgetActionPlanCard({
    super.key,
    required this.args,
    required this.onApprove,
    required this.onReject,
    this.isResolved = false,
    this.resolutionText,
  });

  final Map<String, Object?> args;
  final void Function(Set<String> selectedActionIds) onApprove;
  final VoidCallback onReject;
  final bool isResolved;
  final String? resolutionText;

  @override
  State<BudgetActionPlanCard> createState() => _BudgetActionPlanCardState();
}

class _BudgetActionPlanCardState extends State<BudgetActionPlanCard> {
  late final Set<String> _selectedIds;

  List<Map<String, Object?>> get _actions {
    final raw = (widget.args['actions'] as List<Object?>?) ?? const [];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, Object?>.from(e))
        .toList();
  }

  @override
  void initState() {
    super.initState();
    _selectedIds = _actions
        .asMap()
        .entries
        .map((e) => e.value['action_id']?.toString() ?? 'act_${e.key}')
        .toSet();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final title = widget.args['title']?.toString() ?? '消费与出行建议方案';
    final totalCost = (widget.args['total_cost'] as num?)?.toDouble() ?? 0.0;
    final remainingAfter =
        (widget.args['remaining_after'] as num?)?.toDouble() ?? 0.0;
    final tip = widget.args['alternative_tip']?.toString() ?? '';
    final items = ((widget.args['items'] as List<Object?>?) ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, Object?>.from(e))
        .toList();
    final verifyReport = widget.args['verify_report'] is Map
        ? Map<String, Object?>.from(widget.args['verify_report'] as Map)
        : const <String, Object?>{};
    final passed = verifyReport['passed'] == true;
    final badges = ((verifyReport['badges'] as List<Object?>?) ?? const [])
        .map((e) => e.toString())
        .toList();
    final actions = _actions;

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Material(
        color: scheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: scheme.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                passed ? Icons.verified_outlined : Icons.warning_amber_rounded,
                size: 18,
                color: passed
                    ? const Color(0xFF137333)
                    : const Color(0xFFB06000),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Text(
                '¥${totalCost.toStringAsFixed(0)}',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: scheme.primary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (badges.isNotEmpty)
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                ...badges.map(
                  (b) => Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFE6F4EA),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '✓ $b',
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF137333),
                      ),
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '执行后余 ¥${remainingAfter.toStringAsFixed(0)}',
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          if (items.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                children: items.map((item) {
                  final name = item['name']?.toString() ?? '';
                  final cat = item['category']?.toString() ?? '';
                  final cost = (item['cost'] as num?)?.toDouble() ?? 0.0;
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '$name ($cat)',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        Text(
                          '¥${cost.toStringAsFixed(0)}',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ),
          ],
          if (tip.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '省钱贴士：$tip',
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ],
          if (actions.isNotEmpty) ...[
            const SizedBox(height: 10),
            const Text(
              '勾选要落地的行动：',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
            ...actions.asMap().entries.map((entry) {
              final actId =
                  entry.value['action_id']?.toString() ?? 'act_${entry.key}';
              final actTitle = entry.value['title']?.toString() ?? '行动项';
              final checked = _selectedIds.contains(actId);
              return CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: checked,
                onChanged: widget.isResolved
                    ? null
                    : (val) {
                        setState(() {
                          if (val == true) {
                            _selectedIds.add(actId);
                          } else {
                            _selectedIds.remove(actId);
                          }
                        });
                      },
                title: Text(actTitle, style: const TextStyle(fontSize: 13)),
              );
            }),
          ],
          const SizedBox(height: 10),
          if (widget.isResolved)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                widget.resolutionText ?? '已处理',
                style: TextStyle(
                  fontSize: 12,
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w500,
                ),
              ),
            )
          else
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: widget.onReject,
                    child: const Text('暂不落地'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: FilledButton(
                    key: const Key('budget_plan_approve_btn'),
                    onPressed: () => widget.onApprove(_selectedIds),
                    child: const Text('确认落地执行'),
                  ),
                ),
              ],
            ),
        ],
      ),
        ),
      ),
    );
  }
}
