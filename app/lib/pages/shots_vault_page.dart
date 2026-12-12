import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../models/ledger_entry.dart';
import '../models/local_model_info.dart';
import '../models/reminder_item.dart';
import '../models/shot_memory.dart';
import '../providers/chat_provider.dart';
import '../providers/ledger_provider.dart';
import '../providers/reminder_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/shots_provider.dart';
import '../services/receipt_ocr_parser.dart';
import '../services/shot_classifier_service.dart';
import '../services/ingest_analyzer_client.dart';
import '../widgets/ledger_entry_editor_sheet.dart';

/// M9b · Tab 2「截忆」页面（Google App 纯白风格，iOS 截屏相册离线同步 + 512 维语义秒搜 + 小票联动记账）。
class ShotsVaultPage extends ConsumerStatefulWidget {
  const ShotsVaultPage({
    super.key,
    this.onAskAssistantWithShot,
  });

  final ValueChanged<ShotMemory>? onAskAssistantWithShot;

  @override
  ConsumerState<ShotsVaultPage> createState() => _ShotsVaultPageState();
}

class _ShotsVaultPageState extends ConsumerState<ShotsVaultPage> {
  final TextEditingController _searchCtrl = TextEditingController();
  bool _isSummarizing = false;
  ShotsSummaryResult? _summaryResult;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _syncScreenshots() async {
    try {
      final result = await ref
          .read(shotsProvider.notifier)
          .syncRecentScreenshots(limit: 15);
      if (!mounted) return;
      if (!result.granted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请在系统设置中授权相册读取权限，或点击右侧「导入单张」')),
        );
        return;
      }

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '同步完成：新增 ${result.addedCount} 条截忆，跳过 ${result.skippedCount} 条已索引',
          ),
        ),
      );

      if (result.receiptCandidates.isNotEmpty) {
        await _promptBookReceiptShot(result.receiptCandidates.first);
      }
    } catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('同步截图失败：$err')));
    }
  }

  Future<void> _importSingleShot() async {
    try {
      final ocr = await ref.read(ocrRepositoryProvider).pickAndRecognizeText();
      if (!mounted || ocr.cancelled || ocr.text.trim().isEmpty) return;

      final savedShot = await ref
          .read(shotsProvider.notifier)
          .ingestOcrText(ocrText: ocr.text);
      if (!mounted) return;

      if (savedShot.category == ShotCategory.receipt) {
        await _promptBookReceiptShot(savedShot);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已离线归档至「${savedShot.category.label}」')),
        );
      }
    } catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('导入截图失败：$err')));
    }
  }

  Future<void> _promptBookReceiptShot(ShotMemory shot) async {
    final settings = ref.read(settingsProvider);
    final parser = ReceiptOcrParser(
      localLlm: ref.read(localLlmBridgeProvider),
      enableLocalLlmFallback: settings.activeModel?.status.name == 'ready',
    );
    final parsed = await parser.parse(shot.ocrText, now: shot.capturedAt);
    final ledgerNotifier = ref.read(ledgerProvider.notifier);
    final dup = parsed.amount > 0
        ? await ledgerNotifier.findDuplicateCandidate(
            amount: parsed.amount,
            merchant: parsed.merchant,
            occurredAt: parsed.occurredAt,
          )
        : null;
    if (!mounted) return;

    final savedEntry = await showLedgerEntryEditorSheet(
      context,
      initialEntry: parsed.toDraftEntry(
        source: LedgerEntrySource.screenshot,
        screenshotId: shot.id,
      ),
      duplicateCandidate: dup,
      ocrConfidence: parsed.confidence,
    );
    if (savedEntry != null) {
      final persisted = await ledgerNotifier.saveEntry(savedEntry);
      if (shot.id != null && persisted.id != null) {
        await ref
            .read(shotsProvider.notifier)
            .linkLedgerEntry(shot.id!, persisted.id!);
      }
    }
  }

  Future<void> _createReminderFromShot(ShotMemory shot) async {
    try {
      final created = await ref.read(reminderProvider.notifier).createReminder(
            ReminderDraft(
              title: shot.summary,
              dueDate: DateTime.now().add(const Duration(days: 1)),
              notes: shot.ocrText,
            ),
            idempotencyKey:
                'shot-${shot.id ?? shot.capturedAt.millisecondsSinceEpoch}',
          );
      if (!mounted) return;
      if (created == null) {
        final msg =
            ref.read(reminderProvider).errorMessage ?? '请先授权系统提醒事项权限';
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已加入系统提醒事项：${created.title}')),
      );
    } catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('创建提醒失败：$err')),
      );
    }
  }

  void _previewFullThumbnail(ShotMemory shot) {
    if (shot.imagePath.isEmpty || !File(shot.imagePath).existsSync()) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.black,
        insetPadding: const EdgeInsets.all(16),
        child: Stack(
          children: [
            InteractiveViewer(
              child: Image.file(
                File(shot.imagePath),
                fit: BoxFit.contain,
              ),
            ),
            Positioned(
              top: 8,
              right: 8,
              child: IconButton(
                onPressed: () => Navigator.of(ctx).pop(),
                icon: const Icon(Icons.close_rounded, color: Colors.white),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _summarizeCurrentShots(List<ShotMemory> items) async {
    if (_isSummarizing || items.isEmpty) return;
    setState(() => _isSummarizing = true);
    try {
      final mode = ref.read(settingsProvider).inferenceMode;
      final res = await ref.read(ingestAnalyzerClientProvider).summarizeShots(
            query: _searchCtrl.text.trim(),
            shots: items,
            forceLocalOnly: mode == InferenceMode.localOnly,
          );
      if (mounted) {
        setState(() => _summaryResult = res);
      }
    } catch (err) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('归纳失败：$err')),
        );
      }
    } finally {
      if (mounted) setState(() => _isSummarizing = false);
    }
  }

  Future<void> _showShotDetail(ShotMemory shot) async {
    final scheme = Theme.of(context).colorScheme;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: scheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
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
                        shot.category.label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: scheme.onPrimaryContainer,
                        ),
                      ),
                    ),
                    const Spacer(),
                    if (shot.linkedLedgerId != null)
                      Text(
                        '已关联账单 #${shot.linkedLedgerId}',
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  shot.summary,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: scheme.outlineVariant),
                  ),
                  child: SelectableText(
                    shot.ocrText,
                    style: const TextStyle(fontSize: 13, height: 1.5),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () {
                          Navigator.of(ctx).pop();
                          _promptBookReceiptShot(shot);
                        },
                        icon: const Icon(Icons.receipt_long_outlined, size: 18),
                        label: const Text('转记一笔'),
                      ),
                    ),
                    if (widget.onAskAssistantWithShot != null) ...[
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: () {
                            Navigator.of(ctx).pop();
                            widget.onAskAssistantWithShot!(shot);
                          },
                          icon: const Icon(Icons.chat_bubble_outline, size: 18),
                          label: const Text('结合预算规划'),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(shotsProvider);
    final scheme = Theme.of(context).colorScheme;
    final items = state.displayedShots;
    final pendingReceiptCount = state.shots
        .where(
          (s) =>
              ShotClassifierService.detectQuickAction(s) ==
              ShotQuickAction.bookReceipt,
        )
        .length;
    final pendingReminderCount = state.shots
        .where(
          (s) =>
              ShotClassifierService.detectQuickAction(s) ==
              ShotQuickAction.createReminder,
        )
        .length;

    return Scaffold(
      backgroundColor: scheme.surface,
      appBar: AppBar(
        backgroundColor: scheme.surface,
        title: Row(
          children: [
            const Text('截忆'),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Text(
                '${state.shots.length} 张 · 纯本地',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
            child: Column(
              children: [
                TextField(
                  key: const Key('shots_search_field'),
                  controller: _searchCtrl,
                  onChanged: (v) =>
                      ref.read(shotsProvider.notifier).search(v),
                  decoration: InputDecoration(
                    hintText: '语义秒搜截图，如：咖啡馆、小票、取件码、旅游攻略',
                    prefixIcon: const Icon(Icons.search_rounded, size: 20),
                    suffixIcon: state.searchQuery.isNotEmpty
                        ? IconButton(
                            onPressed: () {
                              _searchCtrl.clear();
                              ref.read(shotsProvider.notifier).search('');
                            },
                            icon: const Icon(Icons.close_rounded, size: 18),
                          )
                        : null,
                    filled: true,
                    fillColor: scheme.surfaceContainerLow,
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        key: const Key('sync_screenshots_btn'),
                        onPressed: state.isSyncing ? null : _syncScreenshots,
                        icon: state.isSyncing
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(
                                Icons.photo_library_outlined,
                                size: 18,
                              ),
                        label: Text(
                          state.isSyncing ? '离线 OCR 索引中...' : '同步 iOS 截屏相册',
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton.icon(
                      key: const Key('import_single_shot_btn'),
                      onPressed: _importSingleShot,
                      icon: const Icon(Icons.add_photo_alternate_outlined, size: 18),
                      label: const Text('导入单张'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: const Text('全部'),
                          selected: state.selectedCategory == null,
                          onSelected: (_) =>
                              ref.read(shotsProvider.notifier).setCategory(null),
                        ),
                      ),
                      ...ShotCategory.values.map((cat) {
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(cat.label),
                            selected: state.selectedCategory == cat,
                            onSelected: (_) => ref
                                .read(shotsProvider.notifier)
                                .setCategory(cat),
                          ),
                        );
                      }),
                    ],
                  ),
                ),
                if (items.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    key: const Key('shots_insights_banner'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: scheme.primary.withValues(alpha: 0.25),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.auto_awesome_outlined,
                          size: 16,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            [
                              if (pendingReceiptCount > 0)
                                '$pendingReceiptCount 笔小票待入账',
                              if (pendingReminderCount > 0)
                                '$pendingReminderCount 条到期/订阅可设提醒',
                              if (pendingReceiptCount == 0 &&
                                  pendingReminderCount == 0)
                                '已筛选 ${items.length} 条杂乱记忆',
                            ].join(' · '),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                            ),
                          ),
                        ),
                        TextButton(
                          key: const Key('shots_ai_summarize_btn'),
                          onPressed: _isSummarizing
                              ? null
                              : () => _summarizeCurrentShots(items),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          child: Text(_isSummarizing ? '归纳中...' : 'AI 归纳'),
                        ),
                      ],
                    ),
                  ),
                ],
                if (_summaryResult != null) ...[
                  const SizedBox(height: 8),
                  Container(
                    key: const Key('shots_summary_card'),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: scheme.outlineVariant),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Expanded(
                              child: Text(
                                '跨截图 AI 归纳结论',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.close_rounded, size: 16),
                              onPressed: () =>
                                  setState(() => _summaryResult = null),
                            ),
                          ],
                        ),
                        Text(
                          _summaryResult!.answer,
                          style: const TextStyle(fontSize: 12.5, height: 1.45),
                        ),
                        for (final h in _summaryResult!.highlights) ...[
                          const SizedBox(height: 4),
                          Text(
                            '• $h',
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: items.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 28),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.collections_bookmark_outlined,
                            size: 40,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(height: 10),
                          const Text(
                            '还没有匹配的截忆',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '点击上方「同步 iOS 截屏相册」，本地 Vision OCR 将自动归档并识别小票',
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                    itemCount: items.length,
                    separatorBuilder: (context, index) => const SizedBox(height: 8),
                    itemBuilder: (context, idx) {
                      final shot = items[idx];
                      return _ShotMemoryCard(
                        shot: shot,
                        onTap: () => _showShotDetail(shot),
                        onTapThumb: () => _previewFullThumbnail(shot),
                        onBookReceipt: () => _promptBookReceiptShot(shot),
                        onCreateReminder: () => _createReminderFromShot(shot),
                        onAskAssistant: widget.onAskAssistantWithShot == null
                            ? null
                            : () => widget.onAskAssistantWithShot!(shot),
                        onDelete: shot.id == null
                            ? null
                            : () => ref
                                  .read(shotsProvider.notifier)
                                  .deleteShot(shot.id!),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _ShotMemoryCard extends StatelessWidget {
  const _ShotMemoryCard({
    required this.shot,
    required this.onTap,
    required this.onTapThumb,
    required this.onBookReceipt,
    required this.onCreateReminder,
    this.onAskAssistant,
    this.onDelete,
  });

  final ShotMemory shot;
  final VoidCallback onTap;
  final VoidCallback onTapThumb;
  final VoidCallback onBookReceipt;
  final VoidCallback onCreateReminder;
  final VoidCallback? onAskAssistant;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hasThumb =
        shot.imagePath.isNotEmpty && File(shot.imagePath).existsSync();
    final quickAction = ShotClassifierService.detectQuickAction(shot);

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: scheme.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            GestureDetector(
              onTap: hasThumb ? onTapThumb : onTap,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: hasThumb
                    ? Image.file(
                        File(shot.imagePath),
                        width: 54,
                        height: 68,
                        fit: BoxFit.cover,
                      )
                    : Container(
                        width: 54,
                        height: 68,
                        color: scheme.surfaceContainerLow,
                        child: Icon(
                          switch (shot.category) {
                            ShotCategory.receipt => Icons.receipt_long_outlined,
                            ShotCategory.guide => Icons.explore_outlined,
                            ShotCategory.voucher => Icons.badge_outlined,
                            ShotCategory.chatNote => Icons.forum_outlined,
                            ShotCategory.other => Icons.image_outlined,
                          },
                          color: scheme.primary,
                        ),
                      ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          shot.category.label,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: scheme.primary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (shot.linkedLedgerId != null)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFFE6F4EA),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: const Text(
                            '已入账',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF137333),
                            ),
                          ),
                        ),
                      const Spacer(),
                      if (onDelete != null)
                        GestureDetector(
                          onTap: onDelete,
                          child: Icon(
                            Icons.close_rounded,
                            size: 16,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    shot.summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    shot.ocrText.replaceAll('\n', ' '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (quickAction == ShotQuickAction.bookReceipt)
                        OutlinedButton.icon(
                          onPressed: onBookReceipt,
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                          ),
                          icon: const Icon(Icons.edit_note_rounded, size: 16),
                          label: const Text(
                            '一键入账',
                            style: TextStyle(fontSize: 12),
                          ),
                        )
                      else if (quickAction == ShotQuickAction.createReminder)
                        OutlinedButton.icon(
                          onPressed: onCreateReminder,
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                          ),
                          icon: const Icon(
                            Icons.notifications_active_outlined,
                            size: 16,
                          ),
                          label: const Text(
                            '设为提醒',
                            style: TextStyle(fontSize: 12),
                          ),
                        )
                      else if (onAskAssistant != null)
                        OutlinedButton.icon(
                          onPressed: onAskAssistant,
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                          ),
                          icon: const Icon(
                            Icons.chat_bubble_outline_rounded,
                            size: 15,
                          ),
                          label: const Text(
                            '问助手',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      if (quickAction != ShotQuickAction.askAssistant &&
                          onAskAssistant != null)
                        TextButton(
                          onPressed: onAskAssistant,
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          child: const Text(
                            '问助手',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
