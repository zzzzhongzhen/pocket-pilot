import 'package:material_ui/material_ui.dart';

import '../models/ledger_entry.dart';
import '../services/receipt_ocr_parser.dart';
import 'ledger_entry_editor_sheet.dart';

/// M9d · 账单列表长截图多条草稿批量确认弹窗（支持勾选剔除、单条微调与一键写入账本）。
Future<List<LedgerEntry>?> showBatchLedgerConfirmSheet(
  BuildContext context, {
  required List<ReceiptParseResult> items,
  LedgerEntrySource source = LedgerEntrySource.camera,
}) {
  final drafts = items
      .map((e) => e.toDraftEntry(source: source))
      .toList(growable: true);

  return showModalBottomSheet<List<LedgerEntry>>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => _BatchLedgerConfirmSheet(initialDrafts: drafts),
  );
}

class _BatchLedgerConfirmSheet extends StatefulWidget {
  const _BatchLedgerConfirmSheet({required this.initialDrafts});

  final List<LedgerEntry> initialDrafts;

  @override
  State<_BatchLedgerConfirmSheet> createState() =>
      _BatchLedgerConfirmSheetState();
}

class _BatchLedgerConfirmSheetState extends State<_BatchLedgerConfirmSheet> {
  late final List<LedgerEntry> _entries;
  late final List<bool> _selected;

  @override
  void initState() {
    super.initState();
    _entries = List<LedgerEntry>.from(widget.initialDrafts);
    _selected = List<bool>.filled(_entries.length, true);
  }

  int get _selectedCount => _selected.where((v) => v).length;

  double get _selectedExpenseTotal {
    var sum = 0.0;
    for (var i = 0; i < _entries.length; i++) {
      if (_selected[i] && _entries[i].type == LedgerEntryType.expense) {
        sum += _entries[i].amount;
      }
    }
    return sum;
  }

  Future<void> _editSingle(int index) async {
    final updated = await showLedgerEntryEditorSheet(
      context,
      initialEntry: _entries[index],
    );
    if (updated != null && mounted) {
      setState(() {
        _entries[index] = updated;
        _selected[index] = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(18, 16, 18, 18 + bottomInset),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.78,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    '识别到多条账单记录',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                  ),
                ),
                TextButton(
                  onPressed: () {
                    final next = _selectedCount < _entries.length;
                    setState(() {
                      for (var i = 0; i < _selected.length; i++) {
                        _selected[i] = next;
                      }
                    });
                  },
                  child: Text(
                    _selectedCount < _entries.length ? '全选' : '全不选',
                  ),
                ),
              ],
            ),
            Text(
              '已拆解 ${_entries.length} 笔交易，可勾选剔除或点击单条修改后批量入账。',
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: _entries.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (context, i) {
                  final entry = _entries[i];
                  final isIncome = entry.type == LedgerEntryType.income;
                  final sign = isIncome ? '+' : '-';
                  final timeStr =
                      '${entry.occurredAt.month.toString().padLeft(2, '0')}-'
                      '${entry.occurredAt.day.toString().padLeft(2, '0')} '
                      '${entry.occurredAt.hour.toString().padLeft(2, '0')}:'
                      '${entry.occurredAt.minute.toString().padLeft(2, '0')}';

                  return Material(
                    color: _selected[i]
                        ? scheme.surfaceContainerLow
                        : scheme.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                      side: BorderSide(
                        color: _selected[i]
                            ? scheme.primary.withValues(alpha: 0.35)
                            : scheme.outlineVariant,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      leading: Checkbox(
                        value: _selected[i],
                        onChanged: (v) =>
                            setState(() => _selected[i] = v ?? false),
                      ),
                      title: Text(
                        entry.merchant,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        '${entry.category} · $timeStr',
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '$sign¥${entry.amount.toStringAsFixed(2)}',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: isIncome
                                  ? const Color(0xFF1E8E3E)
                                  : scheme.onSurface,
                            ),
                          ),
                          IconButton(
                            tooltip: '编辑此条',
                            icon: const Icon(Icons.edit_outlined, size: 18),
                            onPressed: () => _editSingle(i),
                          ),
                        ],
                      ),
                      onTap: () => _editSingle(i),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 14),
            FilledButton(
              key: const Key('batch_confirm_save_btn'),
              onPressed: _selectedCount == 0
                  ? null
                  : () {
                      final chosen = <LedgerEntry>[
                        for (var i = 0; i < _entries.length; i++)
                          if (_selected[i]) _entries[i],
                      ];
                      Navigator.of(context).pop(chosen);
                    },
              child: Text(
                '批量写入 $_selectedCount 笔账单'
                '${_selectedExpenseTotal > 0 ? '（支出 ¥${_selectedExpenseTotal.toStringAsFixed(2)}）' : ''}',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
