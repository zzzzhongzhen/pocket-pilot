import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../models/financial_profile.dart';
import '../models/ledger_entry.dart';
import '../providers/chat_provider.dart';
import '../providers/ledger_provider.dart';
import '../providers/settings_provider.dart';
import '../services/receipt_ocr_parser.dart';
import '../widgets/batch_ledger_confirm_sheet.dart';
import '../widgets/ledger_entry_editor_sheet.dart';

/// M9a · Tab 3「账本」页面（Google App 纯白风格，本地加密账本 + 资金画像 + 拍小票自动填）。
class LedgerPage extends ConsumerStatefulWidget {
  const LedgerPage({super.key});

  @override
  ConsumerState<LedgerPage> createState() => _LedgerPageState();
}

class _LedgerPageState extends ConsumerState<LedgerPage> {
  bool _isParsingOcr = false;

  Future<void> _scanReceiptAndBook() async {
    if (_isParsingOcr) return;
    setState(() => _isParsingOcr = true);
    try {
      final ocrRepo = ref.read(ocrRepositoryProvider);
      final ocr = await ocrRepo.pickAndRecognizeText();
      if (!mounted || ocr.cancelled || ocr.text.trim().isEmpty) return;

      final settings = ref.read(settingsProvider);
      final parser = ReceiptOcrParser(
        localLlm: ref.read(localLlmBridgeProvider),
        enableLocalLlmFallback:
            settings.activeModel?.status.name == 'ready',
      );
      final batch = await parser.parseBatch(ocr.text);
      if (!mounted || batch.isEmpty) return;

      final ledgerNotifier = ref.read(ledgerProvider.notifier);
      if (batch.length >= 2) {
        setState(() => _isParsingOcr = false);
        final chosen = await showBatchLedgerConfirmSheet(
          context,
          items: batch,
          source: LedgerEntrySource.camera,
        );
        if (chosen != null && chosen.isNotEmpty) {
          for (final entry in chosen) {
            await ledgerNotifier.saveEntry(entry);
          }
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('已批量写入 ${chosen.length} 笔账单')),
            );
          }
        }
        return;
      }

      final parsed = batch.first;
      final dup = parsed.amount > 0
          ? await ledgerNotifier.findDuplicateCandidate(
              amount: parsed.amount,
              merchant: parsed.merchant,
              occurredAt: parsed.occurredAt,
            )
          : null;
      if (!mounted) return;
      setState(() => _isParsingOcr = false);

      final saved = await showLedgerEntryEditorSheet(
        context,
        initialEntry: parsed.toDraftEntry(source: LedgerEntrySource.camera),
        duplicateCandidate: dup,
        ocrConfidence: parsed.confidence,
      );
      if (saved != null) {
        await ledgerNotifier.saveEntry(saved);
      }
    } catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('小票识别失败：$err')));
    } finally {
      if (mounted) {
        setState(() => _isParsingOcr = false);
      }
    }
  }

  Future<void> _openManualEditor({LedgerEntry? existing}) async {
    final saved = await showLedgerEntryEditorSheet(
      context,
      initialEntry: existing,
    );
    if (saved != null) {
      await ref.read(ledgerProvider.notifier).saveEntry(saved);
    }
  }

  Future<void> _editFinancialProfile(FinancialProfile current) async {
    final budgetCtrl = TextEditingController(
      text: current.monthlyBudget.toStringAsFixed(0),
    );
    final savingsCtrl = TextEditingController(
      text: current.availableSavings.toStringAsFixed(0),
    );
    final fixedCtrl = TextEditingController(
      text: current.fixedMonthlyExpense.toStringAsFixed(0),
    );
    final goalCtrl = TextEditingController(
      text: current.savingsGoal.toStringAsFixed(0),
    );

    final updated = await showModalBottomSheet<FinancialProfile>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        final bottom = MediaQuery.of(ctx).viewInsets.bottom;
        return Padding(
          padding: EdgeInsets.fromLTRB(20, 18, 20, 20 + bottom),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  '本地资金画像设置',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  '真实存款与固定开支仅存在手机本地，上云建议时自动脱敏为预算区间。',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: budgetCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '本月总预算 (¥)'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: savingsCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '当前可用结余 / 存款 (¥，仅本地)',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: fixedCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '每月固定开支（房租/水电等，¥）',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: goalCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '本月存钱目标 (¥)'),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: () {
                    Navigator.of(ctx).pop(
                      current.copyWith(
                        monthlyBudget:
                            double.tryParse(budgetCtrl.text.trim()) ??
                            current.monthlyBudget,
                        availableSavings:
                            double.tryParse(savingsCtrl.text.trim()) ??
                            current.availableSavings,
                        fixedMonthlyExpense:
                            double.tryParse(fixedCtrl.text.trim()) ??
                            current.fixedMonthlyExpense,
                        savingsGoal:
                            double.tryParse(goalCtrl.text.trim()) ??
                            current.savingsGoal,
                      ),
                    );
                  },
                  child: const Text('保存资金画像'),
                ),
              ],
            ),
          ),
        );
      },
    );

    if (updated != null) {
      await ref.read(ledgerProvider.notifier).saveProfile(updated);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(ledgerProvider);
    final scheme = Theme.of(context).colorScheme;
    final monthLabel =
        '${state.selectedMonth.year}年${state.selectedMonth.month}月';

    return Scaffold(
      backgroundColor: scheme.surface,
      appBar: AppBar(
        backgroundColor: scheme.surface,
        title: Row(
          children: [
            const Text('账本'),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Text(
                monthLabel,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton.icon(
            onPressed: () => _editFinancialProfile(state.profile),
            icon: const Icon(Icons.account_balance_wallet_outlined, size: 18),
            label: const Text('资金画像'),
          ),
          IconButton(
            tooltip: '手动记一笔',
            onPressed: () => _openManualEditor(),
            icon: const Icon(Icons.add_rounded),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          _BudgetOverviewCard(
            state: state,
            onEditProfile: () => _editFinancialProfile(state.profile),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  key: const Key('scan_receipt_btn'),
                  onPressed: _isParsingOcr ? null : _scanReceiptAndBook,
                  icon: _isParsingOcr
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.document_scanner_outlined, size: 18),
                  label: Text(_isParsingOcr ? '离线识别中...' : '拍小票 / 截图记账'),
                ),
              ),
              const SizedBox(width: 10),
              OutlinedButton.icon(
                key: const Key('manual_book_btn'),
                onPressed: () => _openManualEditor(),
                icon: const Icon(Icons.edit_outlined, size: 18),
                label: const Text('手动记一笔'),
              ),
            ],
          ),
          if (state.expenseByCategory.isNotEmpty) ...[
            const SizedBox(height: 14),
            _CategorySummaryStrip(state: state),
          ],
          const SizedBox(height: 16),
          Row(
            children: [
              const Text(
                '收支明细',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              Text(
                '${state.filteredEntries.length} 笔',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: ['全部', ...LedgerEntry.defaultExpenseCategories].map((
                cat,
              ) {
                final selected = state.selectedCategory == cat;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(cat),
                    selected: selected,
                    onSelected: (_) => ref
                        .read(ledgerProvider.notifier)
                        .setCategoryFilter(cat),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 10),
          if (state.filteredEntries.isEmpty)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 20),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Column(
                children: [
                  Icon(
                    Icons.receipt_long_outlined,
                    size: 36,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    '本月暂无流水',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '点击上方「拍小票 / 截图记账」自动识别时间、地址与金额',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            )
          else
            ...state.filteredEntries.map(
              (entry) => Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _LedgerEntryTile(
                  entry: entry,
                  onTap: () => _openManualEditor(existing: entry),
                  onDelete: entry.id == null
                      ? null
                      : () => ref
                            .read(ledgerProvider.notifier)
                            .deleteEntry(entry.id!),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _BudgetOverviewCard extends StatelessWidget {
  const _BudgetOverviewCard({required this.state, required this.onEditProfile});

  final LedgerState state;
  final VoidCallback onEditProfile;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final healthColor = switch (state.budgetHealthStatus) {
      BudgetHealthStatus.healthy => scheme.primary,
      BudgetHealthStatus.warning => const Color(0xFFB06000),
      BudgetHealthStatus.over => const Color(0xFFD93025),
    };

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '本月剩余预算',
                style: TextStyle(
                  fontSize: 13,
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const Spacer(),
              InkWell(
                onTap: onEditProfile,
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  child: Text(
                    '总额 ¥${state.profile.monthlyBudget.toStringAsFixed(0)} · 编辑',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '¥${state.remainingBudget.toStringAsFixed(2)}',
            style: TextStyle(
              fontSize: 28,
              fontWeight: FontWeight.w700,
              color: healthColor,
              letterSpacing: -0.5,
            ),
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: state.budgetUsedRatio.clamp(0.0, 1.0),
              minHeight: 7,
              backgroundColor: scheme.surfaceContainer,
              color: healthColor,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              _MetricCell(
                label: '本月已花',
                value: '¥${state.totalExpenseThisMonth.toStringAsFixed(0)}',
              ),
              _MetricCell(
                label: '今日已花',
                value: '¥${state.todayExpense.toStringAsFixed(0)}',
              ),
              _MetricCell(
                label: '日均安全额度',
                value: '¥${state.dailySafeSpend.toStringAsFixed(0)}',
              ),
              _MetricCell(
                label: '存钱目标',
                value: '¥${state.profile.savingsGoal.toStringAsFixed(0)}',
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _MetricCell extends StatelessWidget {
  const _MetricCell({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
          ),
        ],
      ),
    );
  }
}

class _CategorySummaryStrip extends StatelessWidget {
  const _CategorySummaryStrip({required this.state});

  final LedgerState state;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sorted = state.expenseByCategory.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Wrap(
        spacing: 14,
        runSpacing: 8,
        children: sorted.take(5).map((e) {
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                e.key,
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(width: 4),
              Text(
                '¥${e.value.toStringAsFixed(0)}',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          );
        }).toList(),
      ),
    );
  }
}

class _LedgerEntryTile extends StatelessWidget {
  const _LedgerEntryTile({
    required this.entry,
    required this.onTap,
    this.onDelete,
  });

  final LedgerEntry entry;
  final VoidCallback onTap;
  final VoidCallback? onDelete;

  String _formatDate(DateTime dt) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isIncome = entry.type == LedgerEntryType.income;
    final subtitleParts = <String>[
      entry.category,
      _formatDate(entry.occurredAt),
      if (entry.address.isNotEmpty) entry.address,
    ];

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: scheme.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: isIncome
                    ? const Color(0xFFE6F4EA)
                    : scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(
                isIncome
                    ? Icons.south_west_rounded
                    : Icons.receipt_outlined,
                size: 18,
                color: isIncome
                    ? const Color(0xFF137333)
                    : scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.merchant,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitleParts.join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  '${isIncome ? '+' : '-'}¥${entry.amount.toStringAsFixed(2)}',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: isIncome
                        ? const Color(0xFF137333)
                        : scheme.onSurface,
                  ),
                ),
                if (entry.screenshotId != null)
                  Text(
                    '已关联截忆',
                    style: TextStyle(fontSize: 10, color: scheme.primary),
                  ),
              ],
            ),
            if (onDelete != null)
              IconButton(
                tooltip: '删除',
                onPressed: onDelete,
                icon: Icon(
                  Icons.close_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
