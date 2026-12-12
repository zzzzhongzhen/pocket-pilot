import 'package:material_ui/material_ui.dart';

import '../models/ledger_entry.dart';
import '../models/unified_action_draft.dart';

/// M10b · 四合一可编辑行动草稿卡（支持 记账 / 日历 / 提醒 / 备忘 切换与现场编辑）。
class UnifiedActionDraftCard extends StatefulWidget {
  const UnifiedActionDraftCard({
    super.key,
    required this.bundle,
    required this.onCommit,
  });

  final IngestAnalysisBundle bundle;
  final Future<void> Function(List<UnifiedActionDraft> chosen) onCommit;

  @override
  State<UnifiedActionDraftCard> createState() => _UnifiedActionDraftCardState();
}

class _UnifiedActionDraftCardState extends State<UnifiedActionDraftCard> {
  late List<UnifiedActionDraft> _drafts;
  final Map<String, TextEditingController> _titleCtrls = {};
  final Map<String, TextEditingController> _amountCtrls = {};
  final Map<String, TextEditingController> _notesCtrls = {};
  bool _committing = false;

  @override
  void initState() {
    super.initState();
    _initDraftControllers(widget.bundle.drafts);
  }

  void _initDraftControllers(List<UnifiedActionDraft> drafts) {
    _drafts = List<UnifiedActionDraft>.from(drafts);
    for (final d in _drafts) {
      _titleCtrls.putIfAbsent(d.id, () => TextEditingController(text: d.title));
      _amountCtrls.putIfAbsent(
        d.id,
        () => TextEditingController(
          text: d.amount > 0 ? d.amount.toStringAsFixed(2) : '',
        ),
      );
      _notesCtrls.putIfAbsent(d.id, () => TextEditingController(text: d.notes));
    }
  }

  @override
  void didUpdateWidget(covariant UnifiedActionDraftCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bundle != widget.bundle) {
      _drafts = List<UnifiedActionDraft>.from(widget.bundle.drafts);
    }
  }

  @override
  void dispose() {
    for (final c in _titleCtrls.values) {
      c.dispose();
    }
    for (final c in _amountCtrls.values) {
      c.dispose();
    }
    for (final c in _notesCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  List<UnifiedActionDraft> _collectEditedSelected() {
    final out = <UnifiedActionDraft>[];
    for (final d in _drafts) {
      if (!d.selected) continue;
      final editedTitle = _titleCtrls[d.id]?.text.trim() ?? d.title;
      final editedAmt =
          double.tryParse(_amountCtrls[d.id]?.text.trim() ?? '') ?? d.amount;
      final editedNotes = _notesCtrls[d.id]?.text.trim() ?? d.notes;
      out.add(
        d.copyWith(
          title: editedTitle.isEmpty ? d.title : editedTitle,
          amount: editedAmt,
          notes: editedNotes,
        ),
      );
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final selectedCount = _drafts.where((d) => d.selected).length;
    final isCommitted = widget.bundle.isCommitted;

    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: scheme.primaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  widget.bundle.relation.label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: scheme.onPrimaryContainer,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.bundle.summary.isNotEmpty
                      ? widget.bundle.summary
                      : '结构化可编辑草稿',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          if (widget.bundle.relationReason.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              widget.bundle.relationReason,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 10),
          for (var i = 0; i < _drafts.length; i++) ...[
            _buildDraftItem(context, i, isCommitted),
            if (i != _drafts.length - 1) const SizedBox(height: 10),
          ],
          const SizedBox(height: 12),
          if (isCommitted)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 8),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: const Color(0xFFE6F4EA),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Text(
                '已确认并写入对应清单/记忆库',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF137333),
                ),
              ),
            )
          else
            FilledButton.icon(
              key: const Key('unified_draft_commit_btn'),
              onPressed: (_committing || selectedCount == 0)
                  ? null
                  : () async {
                      setState(() => _committing = true);
                      try {
                        await widget.onCommit(_collectEditedSelected());
                      } finally {
                        if (mounted) setState(() => _committing = false);
                      }
                    },
              icon: _committing
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.check_rounded, size: 18),
              label: Text('确认添加（$selectedCount 项）'),
            ),
        ],
      ),
    );
  }

  Widget _buildDraftItem(BuildContext context, int index, bool readOnly) {
    final d = _drafts[index];
    final scheme = Theme.of(context).colorScheme;

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: d.selected
              ? scheme.primary.withValues(alpha: 0.4)
              : scheme.outlineVariant,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Checkbox(
                value: d.selected,
                visualDensity: VisualDensity.compact,
                onChanged: readOnly
                    ? null
                    : (v) => setState(
                        () => _drafts[index] = d.copyWith(selected: v ?? false),
                      ),
              ),
              Expanded(
                child: Wrap(
                  spacing: 4,
                  children: [
                    for (final k in UnifiedActionKind.values)
                      ChoiceChip(
                        label: Text(
                          k.label,
                          style: const TextStyle(fontSize: 11),
                        ),
                        visualDensity: VisualDensity.compact,
                        selected: d.kind == k,
                        onSelected: readOnly
                            ? null
                            : (_) => setState(
                                () => _drafts[index] = d.copyWith(kind: k),
                              ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          TextField(
            key: Key('unified_draft_title_$index'),
            controller: _titleCtrls[d.id],
            enabled: !readOnly,
            decoration: const InputDecoration(
              labelText: '标题 / 商户 / 事项',
              isDense: true,
            ),
          ),
          if (d.kind == UnifiedActionKind.ledger) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: Key('unified_draft_amount_$index'),
                    controller: _amountCtrls[d.id],
                    enabled: !readOnly,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: const InputDecoration(
                      labelText: '金额 (¥)',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: LedgerEntry.defaultExpenseCategories.contains(
                          d.category,
                        )
                        ? d.category
                        : '其他',
                    decoration: const InputDecoration(
                      labelText: '分类',
                      isDense: true,
                    ),
                    items: [
                      for (final c in LedgerEntry.defaultExpenseCategories)
                        DropdownMenuItem(value: c, child: Text(c)),
                    ],
                    onChanged: readOnly
                        ? null
                        : (v) {
                            if (v != null) {
                              setState(
                                () =>
                                    _drafts[index] = d.copyWith(category: v),
                              );
                            }
                          },
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          TextField(
            controller: _notesCtrls[d.id],
            enabled: !readOnly,
            maxLines: 2,
            minLines: 1,
            decoration: InputDecoration(
              labelText: d.startTime != null
                  ? '细节备注（时间：${d.startTime!.month}/${d.startTime!.day} ${d.startTime!.hour.toString().padLeft(2, '0')}:${d.startTime!.minute.toString().padLeft(2, '0')}）'
                  : '细节备注',
              isDense: true,
            ),
          ),
        ],
      ),
    );
  }
}
