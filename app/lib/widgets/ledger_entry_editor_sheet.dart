import 'package:material_ui/material_ui.dart';

import '../models/ledger_entry.dart';

/// M9a · 弹出可编辑记账确认卡（支持小票 OCR 自动回填与手动记一笔）。
Future<LedgerEntry?> showLedgerEntryEditorSheet(
  BuildContext context, {
  LedgerEntry? initialEntry,
  LedgerEntry? duplicateCandidate,
  double? ocrConfidence,
}) {
  return showModalBottomSheet<LedgerEntry>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => LedgerEntryEditorSheet(
      initialEntry: initialEntry,
      duplicateCandidate: duplicateCandidate,
      ocrConfidence: ocrConfidence,
    ),
  );
}

class LedgerEntryEditorSheet extends StatefulWidget {
  const LedgerEntryEditorSheet({
    super.key,
    this.initialEntry,
    this.duplicateCandidate,
    this.ocrConfidence,
  });

  final LedgerEntry? initialEntry;
  final LedgerEntry? duplicateCandidate;
  final double? ocrConfidence;

  @override
  State<LedgerEntryEditorSheet> createState() => _LedgerEntryEditorSheetState();
}

class _LedgerEntryEditorSheetState extends State<LedgerEntryEditorSheet> {
  late LedgerEntryType _type;
  late TextEditingController _amountCtrl;
  late TextEditingController _merchantCtrl;
  late TextEditingController _addressCtrl;
  late TextEditingController _noteCtrl;
  late String _category;
  late DateTime _occurredAt;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    final init = widget.initialEntry;
    _type = init?.type ?? LedgerEntryType.expense;
    _amountCtrl = TextEditingController(
      text: init != null && init.amount > 0
          ? init.amount.toStringAsFixed(2)
          : '',
    );
    _merchantCtrl = TextEditingController(text: init?.merchant ?? '');
    _addressCtrl = TextEditingController(text: init?.address ?? '');
    _noteCtrl = TextEditingController(text: init?.note ?? '');
    _category = init?.category ?? _categoriesFor(_type).first;
    _occurredAt = init?.occurredAt ?? DateTime.now();
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _merchantCtrl.dispose();
    _addressCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  List<String> _categoriesFor(LedgerEntryType type) {
    return type == LedgerEntryType.expense
        ? LedgerEntry.defaultExpenseCategories
        : LedgerEntry.defaultIncomeCategories;
  }

  Future<void> _pickDateTime() async {
    final pickedDate = await showDatePicker(
      context: context,
      initialDate: _occurredAt,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
    );
    if (pickedDate == null || !mounted) return;
    final pickedTime = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_occurredAt),
    );
    if (!mounted) return;
    setState(() {
      _occurredAt = DateTime(
        pickedDate.year,
        pickedDate.month,
        pickedDate.day,
        pickedTime?.hour ?? _occurredAt.hour,
        pickedTime?.minute ?? _occurredAt.minute,
      );
    });
  }

  void _submit() {
    final parsedAmount = double.tryParse(_amountCtrl.text.trim());
    if (parsedAmount == null || parsedAmount <= 0) {
      setState(() => _validationError = '请输入大于 0 的有效金额');
      return;
    }
    final merchant = _merchantCtrl.text.trim().isEmpty
        ? _category
        : _merchantCtrl.text.trim();
    final base = widget.initialEntry;
    final result = LedgerEntry(
      id: base?.id,
      type: _type,
      amount: parsedAmount,
      merchant: merchant,
      category: _category,
      occurredAt: _occurredAt,
      address: _addressCtrl.text.trim(),
      note: _noteCtrl.text.trim(),
      screenshotId: base?.screenshotId,
      source: base?.source ?? LedgerEntrySource.manual,
      isDemo: base?.isDemo ?? false,
      createdAt: base?.createdAt ?? DateTime.now(),
    );
    Navigator.of(context).pop(result);
  }

  String _formatDateTime(DateTime dt) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} '
        '${two(dt.hour)}:${two(dt.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final categories = _categoriesFor(_type);
    if (!categories.contains(_category)) {
      _category = categories.first;
    }
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(20, 14, 20, 20 + bottomInset),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: scheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Text(
                  widget.initialEntry?.id != null
                      ? '编辑账单'
                      : (widget.ocrConfidence != null ? '小票识别入账' : '记一笔'),
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                if (widget.ocrConfidence != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '离线 OCR 识别 ${(widget.ocrConfidence! * 100).round()}%',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: scheme.onPrimaryContainer,
                      ),
                    ),
                  ),
              ],
            ),
            if (widget.duplicateCandidate != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF7E0),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFF9AB00)),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.warning_amber_rounded,
                      size: 18,
                      color: Color(0xFFB06000),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '疑似重复账单：${widget.duplicateCandidate!.merchant} '
                        '¥${widget.duplicateCandidate!.amount.toStringAsFixed(2)}',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF7C4A00),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 14),
            SegmentedButton<LedgerEntryType>(
              segments: const [
                ButtonSegment(
                  value: LedgerEntryType.expense,
                  label: Text('支出'),
                  icon: Icon(Icons.arrow_upward_rounded, size: 16),
                ),
                ButtonSegment(
                  value: LedgerEntryType.income,
                  label: Text('收入'),
                  icon: Icon(Icons.arrow_downward_rounded, size: 16),
                ),
              ],
              selected: {_type},
              onSelectionChanged: (sel) {
                setState(() {
                  _type = sel.first;
                  _category = _categoriesFor(_type).first;
                });
              },
            ),
            const SizedBox(height: 14),
            TextField(
              key: const Key('ledger_amount_field'),
              controller: _amountCtrl,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
              decoration: const InputDecoration(
                labelText: '金额 (¥)',
                prefixText: '¥ ',
                hintText: '0.00',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('ledger_merchant_field'),
              controller: _merchantCtrl,
              decoration: const InputDecoration(
                labelText: '商户 / 项目',
                hintText: '如：星巴克、滴滴出行',
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '分类',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: categories.map((cat) {
                final selected = cat == _category;
                return ChoiceChip(
                  label: Text(cat),
                  selected: selected,
                  onSelected: (_) => setState(() => _category = cat),
                );
              }).toList(),
            ),
            const SizedBox(height: 12),
            InkWell(
              onTap: _pickDateTime,
              borderRadius: BorderRadius.circular(14),
              child: InputDecorator(
                decoration: const InputDecoration(
                  labelText: '时间',
                  suffixIcon: Icon(Icons.calendar_today_outlined, size: 18),
                ),
                child: Text(_formatDateTime(_occurredAt)),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('ledger_address_field'),
              controller: _addressCtrl,
              decoration: const InputDecoration(
                labelText: '地址（可选）',
                hintText: '自动识别或手动补充消费地点',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('ledger_note_field'),
              controller: _noteCtrl,
              decoration: const InputDecoration(
                labelText: '备注（可选）',
                hintText: '商品明细或报销说明',
              ),
            ),
            if (_validationError != null) ...[
              const SizedBox(height: 8),
              Text(
                _validationError!,
                style: TextStyle(color: scheme.error, fontSize: 12),
              ),
            ],
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 2,
                  child: FilledButton(
                    key: const Key('ledger_save_button'),
                    onPressed: _submit,
                    child: const Text('保存入账'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
