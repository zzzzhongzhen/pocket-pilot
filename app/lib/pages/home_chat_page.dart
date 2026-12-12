import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../models/chat_event.dart';
import '../models/chat_message.dart';
import '../models/local_model_info.dart';
import '../models/unified_action_draft.dart';
import '../providers/chat_provider.dart';
import '../providers/ledger_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/shots_provider.dart';
import '../providers/speech_provider.dart';
import '../services/clipboard_intent_detector.dart';
import '../services/deep_link_service.dart';
import '../services/demo_scenario_seeder.dart';
import '../services/message_display_sanitizer.dart';
import '../services/morning_brief_analyzer.dart';
import '../services/ocr_repository.dart';
import '../services/ocr_schedule_parser.dart';
import '../widgets/budget_action_plan_card.dart';
import '../widgets/markdown_message_text.dart';
import '../widgets/multi_action_bundle_card.dart';
import '../widgets/plan_stepper_widget.dart';
import '../widgets/routing_inspector_sheet.dart';
import '../widgets/unified_action_draft_card.dart';
import 'settings_page.dart';

class HomeChatPage extends ConsumerStatefulWidget {
  const HomeChatPage({super.key, this.onSwitchTab});

  final ValueChanged<int>? onSwitchTab;

  @override
  ConsumerState<HomeChatPage> createState() => _HomeChatPageState();
}

class _HomeChatPageState extends ConsumerState<HomeChatPage>
    with WidgetsBindingObserver {
  final TextEditingController _textController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final FocusNode _inputFocusNode = FocusNode();
  final DeepLinkService _deepLinkService = DeepLinkService();
  final ClipboardIntentDetector _clipboardDetector =
      const ClipboardIntentDetector();
  final Set<int> _dismissedClipboardHashes = <int>{};
  StreamSubscription<DeepLinkAction>? _deepLinkSub;
  ClipboardIntentSuggestion? _clipboardSuggestion;
  final List<OcrResult> _pendingOcrAttachments = [];
  bool _isPickingImage = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _initDeepLinks();
    });
  }

  Future<void> _initDeepLinks() async {
    final initial = await _deepLinkService.consumeInitialAction();
    if (mounted && initial != null) {
      _handleDeepLink(initial);
    }
    _deepLinkSub ??= _deepLinkService.actions.listen((action) {
      if (mounted) _handleDeepLink(action);
    });
  }

  void _handleDeepLink(DeepLinkAction action) {
    final mode = ref.read(settingsProvider).inferenceMode;
    switch (action.type) {
      case DeepLinkActionType.voice:
        ref.read(speechProvider.notifier).toggleListening(
          requireOnDeviceOnly: mode == InferenceMode.localOnly,
        );
      case DeepLinkActionType.brief:
        if (!ref.read(chatProvider).isBusy) {
          ref.read(chatProvider.notifier).generateMorningBrief();
        }
      case DeepLinkActionType.capture:
        final captured = action.text?.trim() ?? '';
        if (captured.isNotEmpty) {
          _textController.value = TextEditingValue(
            text: captured,
            selection: TextSelection.collapsed(offset: captured.length),
          );
          if (!ref.read(chatProvider).isBusy) {
            unawaited(ref.read(chatProvider.notifier).sendMessage(captured));
            _textController.clear();
          }
        }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_scanClipboardLocally());
      unawaited(ref.read(ledgerProvider.notifier).load());
      unawaited(ref.read(shotsProvider.notifier).load());
    }
  }

  Future<void> _scanClipboardLocally() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted) return;
      final hit = _clipboardDetector.detect(
        data?.text,
        dismissedFingerprints: _dismissedClipboardHashes,
      );
      if (hit != null && mounted) {
        setState(() => _clipboardSuggestion = hit);
      }
    } catch (_) {
      // 剪贴板不可读取或无文本时静默忽略
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_deepLinkSub?.cancel());
    _textController.dispose();
    _scrollController.dispose();
    _inputFocusNode.dispose();
    super.dispose();
  }

  void _showModeSwitcher(InferenceMode currentMode) {
    final notifier = ref.read(settingsProvider.notifier);
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) {
        final theme = Theme.of(sheetCtx);
        final colors = theme.colorScheme;
        final items = [
          (
            mode: InferenceMode.auto,
            icon: Icons.auto_awesome_rounded,
            title: '智能自动路由',
            subtitle: '隐私强锁手机本地，复杂跨步规划自动交由云端',
          ),
          (
            mode: InferenceMode.cloudFirst,
            icon: Icons.cloud_outlined,
            title: '优先云端',
            subtitle: '全程走云端大模型与工具调用，支持弱网断线续传',
          ),
          (
            mode: InferenceMode.localOnly,
            icon: Icons.shield_outlined,
            title: '仅本地隐私模式',
            subtitle: '纯离线运行本地 GGUF + 本地 RAG，零数据出端',
          ),
        ];
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '切换推理模式',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
                for (final item in items) ...[
                  InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () {
                      notifier.setInferenceMode(item.mode);
                      Navigator.of(sheetCtx).pop();
                    },
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      margin: const EdgeInsets.only(bottom: 8),
                      decoration: BoxDecoration(
                        color: currentMode == item.mode
                            ? colors.primaryContainer.withValues(alpha: 0.55)
                            : colors.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: currentMode == item.mode
                              ? colors.primary
                              : colors.outlineVariant,
                          width: currentMode == item.mode ? 1.4 : 1,
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            item.icon,
                            size: 20,
                            color: currentMode == item.mode
                                ? colors.primary
                                : colors.onSurfaceVariant,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.title,
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  item.subtitle,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (currentMode == item.mode)
                            Icon(
                              Icons.check_circle_rounded,
                              size: 20,
                              color: colors.primary,
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  void _scrollToBottom() {
    if (!_scrollController.hasClients) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
  }

  Future<void> _pickImagesToComposer() async {
    if (_isPickingImage || ref.read(chatProvider).isBusy) return;
    setState(() => _isPickingImage = true);
    try {
      final results = await ref
          .read(ocrRepositoryProvider)
          .pickMultipleAndRecognizeText(maxCount: 5);
      if (!mounted || results.isEmpty) return;
      setState(() {
        final room = 5 - _pendingOcrAttachments.length;
        if (room > 0) {
          _pendingOcrAttachments.addAll(results.take(room));
        }
      });
      _inputFocusNode.requestFocus();
    } catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('图片读取失败：$err')),
      );
    } finally {
      if (mounted) {
        setState(() => _isPickingImage = false);
      }
    }
  }

  Future<void> _capturePhotoAndSend() async {
    if (_isPickingImage || ref.read(chatProvider).isBusy) return;
    setState(() => _isPickingImage = true);
    try {
      final ocr = await ref
          .read(ocrRepositoryProvider)
          .capturePhotoAndRecognizeText();
      if (!mounted || ocr.cancelled) return;
      final prompt = _textController.text.trim();
      _textController.clear();
      await ref
          .read(chatProvider.notifier)
          .sendScreenshotAttachment(ocr: ocr, userPrompt: prompt);
      _scrollToBottom();
    } catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('拍照识别失败：$err')),
      );
    } finally {
      if (mounted) {
        setState(() => _isPickingImage = false);
      }
    }
  }

  void _showComposerPlusSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              key: const Key('plus_menu_camera'),
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('拍照识别'),
              subtitle: const Text('拍小票、账单或纸质备忘，确认后直接走 AI 语义理解'),
              onTap: () {
                Navigator.of(ctx).pop();
                unawaited(_capturePhotoAndSend());
              },
            ),
            ListTile(
              key: const Key('plus_menu_gallery'),
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('从相册选图（支持多张）'),
              subtitle: const Text('最多选 5 张，先在输入框预览，点发送后智能关联解析'),
              onTap: () {
                Navigator.of(ctx).pop();
                unawaited(_pickImagesToComposer());
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmClearChat() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空当前对话？'),
        content: const Text('将开启全新对话流（已保存的账本、截忆与备忘不受影响）。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      ref.read(chatProvider.notifier).startNewThread();
    }
  }

  Future<void> _onSend() async {
    final text = _textController.text.trim();
    final attachments = List<OcrResult>.from(_pendingOcrAttachments);
    if (text.isEmpty && attachments.isEmpty) return;
    _textController.clear();
    if (attachments.isNotEmpty) {
      setState(() => _pendingOcrAttachments.clear());
      await ref
          .read(chatProvider.notifier)
          .sendMultiScreenshotAttachments(
            attachments: attachments,
            userPrompt: text,
          );
    } else {
      await ref.read(chatProvider.notifier).sendMessage(text);
    }
    _scrollToBottom();
  }

  @override
  Widget build(BuildContext context) {
    final chatState = ref.watch(chatProvider);
    final speechState = ref.watch(speechProvider);
    final mode = ref.watch(settingsProvider.select((s) => s.inferenceMode));
    final theme = Theme.of(context);

    ref.listen<int>(
      chatProvider.select((s) => s.messages.isEmpty ? 0 : s.messages.last.text.length),
      (_, _) => _scrollToBottom(),
    );
    ref.listen<int>(
      speechProvider.select((s) => s.finalSeq),
      (prev, next) {
        if (prev != next) {
          final spoken = ref.read(speechProvider).finalText.trim();
          if (spoken.isNotEmpty) {
            final current = _textController.text.trim();
            final merged = current.isEmpty ? spoken : '$current $spoken';
            _textController.clear();
            final attachments = List<OcrResult>.from(_pendingOcrAttachments);
            if (attachments.isNotEmpty) {
              setState(() => _pendingOcrAttachments.clear());
              unawaited(
                ref
                    .read(chatProvider.notifier)
                    .sendMultiScreenshotAttachments(
                      attachments: attachments,
                      userPrompt: merged,
                    ),
              );
            } else {
              unawaited(ref.read(chatProvider.notifier).sendMessage(merged));
            }
            _scrollToBottom();
          }
        }
      },
    );

    void openSettings() {
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const SettingsPage()),
      );
    }

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 14,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                'PocketPilot',
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.3,
                ),
              ),
            ),
            const SizedBox(width: 8),
            _ModeSwitcherPill(
              key: const Key('mode_switcher_pill'),
              mode: mode,
              onTap: () => _showModeSwitcher(mode),
            ),
          ],
        ),
        actions: [
          if (chatState.connectionState != ChatConnectionState.idle)
            _StatusChip(connectionState: chatState.connectionState),
          IconButton(
            tooltip: '清空对话',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.delete_sweep_outlined, size: 21),
            onPressed: chatState.messages.isEmpty ? null : _confirmClearChat,
          ),
          IconButton(
            tooltip: '设置',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.tune_rounded, size: 21),
            onPressed: openSettings,
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (chatState.connectionState == ChatConnectionState.disconnected &&
                chatState.errorMessage != null)
              _DisconnectedBanner(
                message: chatState.errorMessage!,
                onRetry: () => ref.read(chatProvider.notifier).retryLastMessage(),
              ),
            if (_clipboardSuggestion != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                child: Material(
                  color: theme.colorScheme.primaryContainer.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(14),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.content_paste_go_rounded,
                          size: 16,
                          color: theme.colorScheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _clipboardSuggestion!.summaryLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: () {
                            final hit = _clipboardSuggestion!;
                            _dismissedClipboardHashes.add(hit.fingerprint);
                            setState(() => _clipboardSuggestion = null);
                            unawaited(
                              ref
                                  .read(chatProvider.notifier)
                                  .sendMessage(hit.rawText),
                            );
                          },
                          child: const Text('一键解析'),
                        ),
                        IconButton(
                          tooltip: '忽略剪贴板提示',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.close, size: 16),
                          onPressed: () {
                            _dismissedClipboardHashes.add(
                              _clipboardSuggestion!.fingerprint,
                            );
                            setState(() => _clipboardSuggestion = null);
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            _AssistantCockpitHeader(
              remainingBudget: ref.watch(ledgerProvider).remainingBudget,
              todayExpense: ref.watch(ledgerProvider).todayExpense,
              shotsCount: ref.watch(shotsProvider).shots.length,
              onTapShots: () => widget.onSwitchTab?.call(1),
              onTapLedger: () => widget.onSwitchTab?.call(2),
            ),
            Expanded(
              child: chatState.messages.isEmpty
                  ? _WelcomeEmptyView(
                      mode: mode,
                      isBusy: chatState.isBusy,
                      onOpenShots: () => widget.onSwitchTab?.call(1),
                      onOpenLedger: () => widget.onSwitchTab?.call(2),
                      onBudgetPlan: () => ref
                          .read(chatProvider.notifier)
                          .sendMessage(
                            DemoScenarioSeeder.highlightBudgetPrompt,
                          ),
                      onPrivacyQuery: () => ref
                          .read(chatProvider.notifier)
                          .sendMessage(
                            DemoScenarioSeeder.highlightPrivacyPrompt,
                          ),
                      onVoiceNote: () => ref
                          .read(speechProvider.notifier)
                          .toggleListening(
                            requireOnDeviceOnly:
                                mode == InferenceMode.localOnly,
                          ),
                      onQuickMemo: () {
                        const prefix = '帮我记一下：';
                        _textController.value = const TextEditingValue(
                          text: prefix,
                          selection: TextSelection.collapsed(
                            offset: prefix.length,
                          ),
                        );
                        _inputFocusNode.requestFocus();
                      },
                    )
                  : ListView.builder(
                      controller: _scrollController,
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 20),
                      itemCount: chatState.messages.length,
                      itemBuilder: (context, index) {
                        final msg = chatState.messages[index];
                        return _MessageBubble(
                          message: msg,
                          onGoDownloadModel: openSettings,
                          onCommitUnifiedDrafts: (chosen) => ref
                              .read(chatProvider.notifier)
                              .commitUnifiedDrafts(msg.id, chosen),
                          onSaveNoteDraft: () => ref
                              .read(chatProvider.notifier)
                              .confirmSaveNoteDraft(msg.id),
                          onApprovalDecision: (approved) => ref
                              .read(chatProvider.notifier)
                              .resolvePendingApproval(
                                msg.id,
                                approved: approved,
                              ),
                          onBatchRescheduleApprove: (selectedOpIds) => ref
                              .read(chatProvider.notifier)
                              .resolvePendingApproval(
                                msg.id,
                                approved: true,
                                selectedOpIds: selectedOpIds,
                              ),
                          onScreenshotDraftEdit: (title, location) => ref
                              .read(chatProvider.notifier)
                              .updateScreenshotDraft(
                                msg.id,
                                title: title,
                                location: location,
                              ),
                          onSaveScreenshotCalendar: (alsoReminder) => ref
                              .read(chatProvider.notifier)
                              .saveScreenshotDraftToCalendar(
                                msg.id,
                                alsoCreateReminder: alsoReminder,
                              ),
                          onSaveScreenshotNote: () => ref
                              .read(chatProvider.notifier)
                              .saveScreenshotDraftToNote(msg.id),
                          onOpenCalendarSettings: () => ref
                              .read(chatProvider.notifier)
                              .openCalendarSystemSettings(),
                          onToggleBundleCalendar: (i, sel) => ref
                              .read(chatProvider.notifier)
                              .toggleMultiActionSelection(
                                msg.id,
                                calendarIndex: i,
                                selected: sel,
                              ),
                          onToggleBundleReminder: (i, sel) => ref
                              .read(chatProvider.notifier)
                              .toggleMultiActionSelection(
                                msg.id,
                                reminderIndex: i,
                                selected: sel,
                              ),
                          onToggleBundleMemory: (i, sel) => ref
                              .read(chatProvider.notifier)
                              .toggleMultiActionSelection(
                                msg.id,
                                memoryIndex: i,
                                selected: sel,
                              ),
                          onExecuteBundle: () => ref
                              .read(chatProvider.notifier)
                              .executeMultiActionBundle(msg.id),
                          onSnoozeBriefReminder: (remId) => ref
                              .read(chatProvider.notifier)
                              .snoozeBriefReminder(msg.id, remId),
                          onCompleteBriefReminder: (remId) => ref
                              .read(chatProvider.notifier)
                              .completeBriefReminder(msg.id, remId),
                        );
                      },
                    ),
            ),
            if (speechState.isListening)
              _SpeechListeningBar(
                partialText: speechState.partialText,
                level: speechState.level,
                isOnDevice: speechState.isOnDevice,
                onCancel: () => ref.read(speechProvider.notifier).cancelListening(),
                onDone: () => ref.read(speechProvider.notifier).stopListening(),
              ),
            if (!speechState.isListening && speechState.errorMessage != null)
              _SpeechErrorBanner(
                message: speechState.errorMessage!,
                needsSettings: speechState.needsSettingsGuidance,
                onOpenSettings: () =>
                    ref.read(speechProvider.notifier).openSystemSettings(),
                onDismiss: () => ref.read(speechProvider.notifier).clearError(),
              ),
            if (_pendingOcrAttachments.isNotEmpty)
              _ComposerAttachmentPreview(
                attachments: _pendingOcrAttachments,
                onRemoveAt: (idx) =>
                    setState(() => _pendingOcrAttachments.removeAt(idx)),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
              child: Container(
                padding: const EdgeInsets.fromLTRB(4, 4, 6, 4),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(
                    color: speechState.isListening
                        ? theme.colorScheme.primary
                        : theme.colorScheme.outlineVariant,
                    width: speechState.isListening ? 1.4 : 1,
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    IconButton(
                      key: const Key('composer_plus_btn'),
                      tooltip: '拍照或选图',
                      visualDensity: VisualDensity.compact,
                      icon: _isPickingImage
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(
                              Icons.add_circle_outline_rounded,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                      onPressed: (chatState.isBusy || _isPickingImage)
                          ? null
                          : _showComposerPlusSheet,
                    ),
                    IconButton(
                      tooltip: speechState.isListening ? '停止听写' : '语音输入',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        speechState.isListening
                            ? Icons.mic_rounded
                            : Icons.mic_none_rounded,
                        color: speechState.isListening
                            ? theme.colorScheme.error
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                      onPressed: chatState.isBusy
                          ? null
                          : () => ref
                                .read(speechProvider.notifier)
                                .toggleListening(
                                  requireOnDeviceOnly:
                                      mode == InferenceMode.localOnly,
                                ),
                    ),
                    Expanded(
                      child: TextField(
                        controller: _textController,
                        focusNode: _inputFocusNode,
                        enabled: !chatState.isBusy,
                        minLines: 1,
                        maxLines: 4,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => _onSend(),
                        decoration: const InputDecoration(
                          hintText: '说点什么，或安排今天的行程…',
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          filled: false,
                          isDense: true,
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 10,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    if (chatState.isBusy)
                      FilledButton.tonalIcon(
                        onPressed: () => ref.read(chatProvider.notifier).stop(),
                        style: FilledButton.styleFrom(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(20),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                        ),
                        icon: const Icon(Icons.stop_circle_outlined, size: 18),
                        label: const Text('停止'),
                      )
                    else
                      FilledButton.icon(
                        onPressed: _onSend,
                        style: FilledButton.styleFrom(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(20),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                        ),
                        icon: const Icon(Icons.arrow_upward_rounded, size: 17),
                        label: const Text('发送'),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.connectionState});

  final ChatConnectionState connectionState;

  @override
  Widget build(BuildContext context) {
    final label = switch (connectionState) {
      ChatConnectionState.idle => '就绪',
      ChatConnectionState.thinking => '思考中...',
      ChatConnectionState.toolCalling => '调工具中...',
      ChatConnectionState.streaming => '生成中...',
      ChatConnectionState.disconnected => '已断开',
      ChatConnectionState.stopped => '已停止',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Chip(
        label: Text(label, style: const TextStyle(fontSize: 12)),
        visualDensity: VisualDensity.compact,
      ),
    );
  }
}

class _DisconnectedBanner extends StatelessWidget {
  const _DisconnectedBanner({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.errorContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Icon(Icons.wifi_off_rounded, size: 18, color: colors.onErrorContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: TextStyle(color: colors.onErrorContainer, fontSize: 13),
              ),
            ),
            TextButton(
              onPressed: onRetry,
              child: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    required this.onGoDownloadModel,
    required this.onSaveNoteDraft,
    required this.onApprovalDecision,
    required this.onBatchRescheduleApprove,
    required this.onScreenshotDraftEdit,
    required this.onSaveScreenshotCalendar,
    required this.onSaveScreenshotNote,
    required this.onOpenCalendarSettings,
    required this.onToggleBundleCalendar,
    required this.onToggleBundleReminder,
    required this.onToggleBundleMemory,
    required this.onExecuteBundle,
    required this.onSnoozeBriefReminder,
    required this.onCompleteBriefReminder,
    this.onCommitUnifiedDrafts,
  });

  final ChatMessage message;
  final VoidCallback onGoDownloadModel;
  final VoidCallback onSaveNoteDraft;
  final ValueChanged<bool> onApprovalDecision;
  final void Function(Set<String> selectedOpIds) onBatchRescheduleApprove;
  final void Function(String title, String location) onScreenshotDraftEdit;
  final ValueChanged<bool> onSaveScreenshotCalendar;
  final VoidCallback onSaveScreenshotNote;
  final VoidCallback onOpenCalendarSettings;
  final void Function(int index, bool selected) onToggleBundleCalendar;
  final void Function(int index, bool selected) onToggleBundleReminder;
  final void Function(int index, bool selected) onToggleBundleMemory;
  final VoidCallback onExecuteBundle;
  final ValueChanged<String> onSnoozeBriefReminder;
  final ValueChanged<String> onCompleteBriefReminder;
  final Future<void> Function(List<UnifiedActionDraft> chosen)?
      onCommitUnifiedDrafts;

  @override
  Widget build(BuildContext context) {
    final isUser = message.role == ChatRole.user;
    final colors = Theme.of(context).colorScheme;

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.86,
        ),
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: isUser ? colors.primary : colors.surface,
          borderRadius: isUser
              ? const BorderRadius.only(
                  topLeft: Radius.circular(18),
                  topRight: Radius.circular(18),
                  bottomLeft: Radius.circular(18),
                  bottomRight: Radius.circular(4),
                )
              : const BorderRadius.only(
                  topLeft: Radius.circular(18),
                  topRight: Radius.circular(18),
                  bottomLeft: Radius.circular(4),
                  bottomRight: Radius.circular(18),
                ),
          border: isUser ? null : Border.all(color: colors.outlineVariant),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!isUser && message.routingAudit != null)
              RoutingBadgeChip(
                audit: message.routingAudit!,
                tokensPerSecond: message.tokensPerSecond,
                onTap: () => showRoutingInspectorSheet(
                  context,
                  audit: message.routingAudit!,
                  message: message,
                ),
              ),
            if (!isUser && message.planSteps.isNotEmpty)
              PlanStepperWidget(
                steps: message.planSteps,
                goal: message.planGoal,
              ),
            for (final tool in message.toolCalls) _ToolCallTile(record: tool),
            if (message.imagePaths.isNotEmpty) ...[
              _MessageImageGallery(
                key: const Key('message_image_gallery'),
                imagePaths: message.imagePaths,
                isUser: isUser,
              ),
              if (message.text.isNotEmpty) const SizedBox(height: 8),
            ],
            if (message.text.isNotEmpty) ...[
              Builder(
                builder: (context) {
                  final displayText = isUser
                      ? message.text
                      : MessageDisplaySanitizer.stripProtocolBlocks(
                          message.text,
                        );
                  if (displayText.isEmpty) {
                    return const SizedBox.shrink();
                  }
                  return isUser
                      ? SelectableText(
                          displayText,
                          style: TextStyle(
                            color: colors.onPrimary,
                            fontSize: 14.5,
                            height: 1.48,
                          ),
                        )
                      : MarkdownMessageText(
                          data: displayText,
                          textColor: colors.onSurface,
                        );
                },
              ),
            ] else if (message.isStreaming)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: colors.primary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '正在思考...',
                    style: TextStyle(
                      color: colors.onSurfaceVariant,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            if (!isUser && message.needsModelDownload)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: FilledButton.tonalIcon(
                  onPressed: onGoDownloadModel,
                  icon: const Icon(Icons.download_rounded, size: 18),
                  label: const Text('前往设置页下载离线模型'),
                ),
              ),
            if (!isUser && message.morningBrief != null)
              _MorningBriefCard(
                report: message.morningBrief!,
                onSnoozeReminder: onSnoozeBriefReminder,
                onCompleteReminder: onCompleteBriefReminder,
              ),
            if (!isUser && message.multiActionBundle != null)
              MultiActionBundleCard(
                bundle: message.multiActionBundle!,
                onToggleCalendar: onToggleBundleCalendar,
                onToggleReminder: onToggleBundleReminder,
                onToggleMemory: onToggleBundleMemory,
                onExecuteAll: onExecuteBundle,
              ),
            if (!isUser && message.unifiedDraftBundle != null)
              UnifiedActionDraftCard(
                bundle: message.unifiedDraftBundle!,
                onCommit: (chosen) async {
                  if (onCommitUnifiedDrafts != null) {
                    await onCommitUnifiedDrafts!(chosen);
                  }
                },
              ),
            if (!isUser && message.pendingApproval != null)
              if (message.pendingApproval!.event.kind ==
                  ActionRequiredKind.budgetActionApproval)
                BudgetActionPlanCard(
                  args: message.pendingApproval!.event.args,
                  isResolved: message.pendingApproval!.decision !=
                      ApprovalDecisionStatus.pending,
                  resolutionText: message.pendingApproval!.executionSummary,
                  onApprove: onBatchRescheduleApprove,
                  onReject: () => onApprovalDecision(false),
                )
              else
                _ApprovalActionCard(
                  approval: message.pendingApproval!,
                  onDecision: onApprovalDecision,
                ),
            if (!isUser && message.screenshotDraft != null)
              _ScreenshotDraftCard(
                draft: message.screenshotDraft!,
                onChanged: onScreenshotDraftEdit,
                onSaveCalendar: onSaveScreenshotCalendar,
                onSaveNote: onSaveScreenshotNote,
                onOpenSettings: onOpenCalendarSettings,
              ),
            if (!isUser && message.noteDraft != null)
              Container(
                margin: const EdgeInsets.only(top: 8),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.surface,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.lock_outline, size: 15, color: colors.primary),
                        const SizedBox(width: 6),
                        const Text(
                          '识别到私人备忘（仅存本地）',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      message.noteDraft!.content,
                      style: const TextStyle(fontSize: 13),
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerRight,
                      child: message.noteDraft!.isSaved
                          ? Text(
                              '已存入本地私人备忘',
                              style: TextStyle(fontSize: 12, color: colors.primary),
                            )
                          : FilledButton.tonal(
                              onPressed: onSaveNoteDraft,
                              child: const Text('确认存入本地'),
                            ),
                    ),
                  ],
                ),
              ),
            if (!isUser &&
                (message.source != null ||
                    message.isStopped ||
                    message.routeReason != null ||
                    (!message.isStreaming && message.text.isNotEmpty)))
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Text(
                        _buildFooterText(message),
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (!message.isStreaming && message.text.isNotEmpty)
                      InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () {
                          Clipboard.setData(ClipboardData(text: message.text));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('已复制到剪贴板'),
                              duration: Duration(seconds: 1),
                            ),
                          );
                        },
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Icon(
                            Icons.copy_rounded,
                            size: 14,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _buildFooterText(ChatMessage msg) {
    final parts = <String>[];
    if (msg.isStopped) {
      parts.add('已手动停止');
    } else if (msg.source != null) {
      parts.add(msg.source == 'local' ? '本地离线' : '云端协同');
    }
    if (msg.latencyMs != null && msg.latencyMs! > 0) {
      final sec = (msg.latencyMs! / 1000).toStringAsFixed(1);
      parts.add('${sec}s');
    }
    if (msg.tokensPerSecond != null && msg.tokensPerSecond! > 0) {
      parts.add('${msg.tokensPerSecond!.toStringAsFixed(1)} tok/s');
    }
    if (msg.recalledMemories.isNotEmpty) {
      parts.add('引用 ${msg.recalledMemories.length} 条本地记忆');
    }
    if (msg.routeReason != null && msg.routeReason!.isNotEmpty) {
      parts.add(msg.routeReason!);
    }
    return parts.join(' · ');
  }
}

/// M4c：高危日历改删/写入人工确认卡（红框警示 + 改动前后对比 + 确认/取消按钮）。
class _ApprovalActionCard extends StatelessWidget {
  const _ApprovalActionCard({
    required this.approval,
    required this.onDecision,
  });

  final PendingApprovalState approval;
  final ValueChanged<bool> onDecision;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final ev = approval.event;
    final isHighRisk = ev.riskLevel == 'high';
    final borderColor = isHighRisk ? colors.error : colors.primary;
    final before = ev.args['before'] is Map
        ? Map<String, Object?>.from(ev.args['before'] as Map)
        : null;
    final after = ev.args['after'] is Map
        ? Map<String, Object?>.from(ev.args['after'] as Map)
        : null;

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor, width: isHighRisk ? 1.5 : 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isHighRisk
                    ? Icons.warning_amber_rounded
                    : Icons.event_available_outlined,
                size: 16,
                color: borderColor,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  isHighRisk ? '高危日历操作确认（需人工审批）' : '确认写入系统日历',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: borderColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(ev.summary, style: const TextStyle(fontSize: 13)),
          if (before != null && (before['title']?.toString().isNotEmpty ?? false))
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '原日程：${before['title']} (${before['start_iso'] ?? ''})',
                style: TextStyle(fontSize: 12, color: colors.error),
              ),
            ),
          if (after != null && (after['title']?.toString().isNotEmpty ?? false))
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '修改为：${after['title']} (${after['start_iso'] ?? ''})',
                style: TextStyle(fontSize: 12, color: colors.primary),
              ),
            ),
          const SizedBox(height: 10),
          switch (approval.decision) {
            ApprovalDecisionStatus.pending => Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                OutlinedButton(
                  onPressed: () => onDecision(false),
                  child: const Text('取消操作'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  style: isHighRisk
                      ? FilledButton.styleFrom(backgroundColor: colors.error)
                      : null,
                  onPressed: () => onDecision(true),
                  child: const Text('确认执行'),
                ),
              ],
            ),
            ApprovalDecisionStatus.executing => const Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(width: 8),
                Text('正在执行系统日历操作...', style: TextStyle(fontSize: 12)),
              ],
            ),
            ApprovalDecisionStatus.approved => Align(
              alignment: Alignment.centerRight,
              child: Text(
                '已确认执行',
                style: TextStyle(fontSize: 12, color: colors.primary),
              ),
            ),
            ApprovalDecisionStatus.cancelled => Align(
              alignment: Alignment.centerRight,
              child: Text(
                '已取消，原日程未变动',
                style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
              ),
            ),
          },
        ],
      ),
    );
  }
}

/// M4d：离线截图 OCR 解析确认卡（支持残缺结果降级手动编辑、折叠原文预览与一键落地）。
class _ScreenshotDraftCard extends StatefulWidget {
  const _ScreenshotDraftCard({
    required this.draft,
    required this.onChanged,
    required this.onSaveCalendar,
    required this.onSaveNote,
    required this.onOpenSettings,
  });

  final ScreenshotDraftState draft;
  final void Function(String title, String location) onChanged;
  final ValueChanged<bool> onSaveCalendar;
  final VoidCallback onSaveNote;
  final VoidCallback onOpenSettings;

  @override
  State<_ScreenshotDraftCard> createState() => _ScreenshotDraftCardState();
}

class _ScreenshotDraftCardState extends State<_ScreenshotDraftCard> {
  late final TextEditingController _titleCtrl = TextEditingController(
    text: widget.draft.title,
  );
  late final TextEditingController _locationCtrl = TextEditingController(
    text: widget.draft.location ?? '',
  );
  bool _showRawText = false;
  bool _alsoCreateReminder = false;

  static String _hm(DateTime dt) =>
      '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

  @override
  void dispose() {
    _titleCtrl.dispose();
    _locationCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final draft = widget.draft;
    final start = draft.start;
    final end = draft.end;
    final timeStr =
        '${start.year}-${start.month.toString().padLeft(2, '0')}-${start.day.toString().padLeft(2, '0')} '
        '${_hm(start)}–${_hm(end)}';

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: draft.conflicts.isNotEmpty
              ? colors.error
              : (draft.isDegraded ? colors.tertiary : colors.outlineVariant),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.document_scanner_outlined, size: 16, color: colors.primary),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  '离线截图解析（原图不出端）',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ),
              TextButton(
                onPressed: () => setState(() => _showRawText = !_showRawText),
                child: Text(_showRawText ? '收起原文' : '查看原文'),
              ),
            ],
          ),
          if (draft.semanticSummary != null && draft.semanticSummary!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                '意图解读：${draft.semanticSummary!}',
                style: TextStyle(
                  fontSize: 12,
                  color: colors.onSurface,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          if (draft.isDegraded && draft.degradedReason != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                draft.degradedReason!,
                style: TextStyle(fontSize: 12, color: colors.error),
              ),
            ),
          if (draft.conflicts.isNotEmpty)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: colors.errorContainer.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final c in draft.conflicts)
                    Text(
                      '⚠️ 时间冲突：与「${c.first.eventId == '__ocr_draft__' ? c.second.title : c.first.title}」'
                      '重叠 ${c.overlapMinutes} 分钟',
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.error,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                ],
              ),
            )
          else if (draft.conflictCheckNote != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                draft.conflictCheckNote!,
                style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
              ),
            ),
          if (draft.aiAdvice != null && draft.aiAdvice!.isNotEmpty)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: colors.primaryContainer.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '💡 写前建议：${draft.aiAdvice!}',
                style: const TextStyle(fontSize: 12, height: 1.35),
              ),
            ),
          if (_showRawText && draft.rawText.isNotEmpty)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: colors.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(draft.rawText, style: const TextStyle(fontSize: 12)),
            ),
          TextField(
            key: const Key('ocr_draft_title_field'),
            controller: _titleCtrl,
            enabled: !draft.isCalendarSaved,
            decoration: const InputDecoration(
              labelText: '日程标题（可手动编辑）',
              border: OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (v) => widget.onChanged(v, _locationCtrl.text),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _locationCtrl,
            enabled: !draft.isCalendarSaved,
            decoration: const InputDecoration(
              labelText: '地点（可选）',
              border: OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (v) => widget.onChanged(_titleCtrl.text, v),
          ),
          const SizedBox(height: 6),
          Text(
            '时间：$timeStr',
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
          if (draft.calendarFeedback != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                children: [
                  Icon(Icons.error_outline, size: 15, color: colors.error),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      draft.calendarFeedback!,
                      style: TextStyle(fontSize: 12, color: colors.error),
                    ),
                  ),
                  if (draft.needsPermissionSettings)
                    TextButton(
                      onPressed: widget.onOpenSettings,
                      child: const Text('前往系统设置'),
                    ),
                ],
              ),
            ),
          if (draft.savedMemoriesCount > 0)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '🧠 已同步沉淀 ${draft.savedMemoriesCount} 条长期记忆',
                style: TextStyle(fontSize: 11, color: colors.primary),
              ),
            ),
          if (!draft.isCalendarSaved)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: GestureDetector(
                onTap: () =>
                    setState(() => _alsoCreateReminder = !_alsoCreateReminder),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 22,
                      height: 22,
                      child: Checkbox(
                        value: _alsoCreateReminder,
                        visualDensity: VisualDensity.compact,
                        onChanged: (v) => setState(
                          () => _alsoCreateReminder = v ?? false,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    const Text(
                      '同步创建提前 30 分钟行前提醒事项',
                      style: TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              if (draft.isNoteSaved)
                Text('已存本地备忘', style: TextStyle(fontSize: 12, color: colors.primary))
              else
                OutlinedButton(
                  onPressed: widget.onSaveNote,
                  child: const Text('存本地备忘'),
                ),
              if (draft.isCalendarSaved)
                Text('已写入系统日历', style: TextStyle(fontSize: 12, color: colors.primary))
              else
                FilledButton(
                  onPressed: () => widget.onSaveCalendar(_alsoCreateReminder),
                  child: const Text('写入日历'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// M4e：确定性今日晨间简报卡（顶部红标撞车 + 蓝标带伞 + 真实今日日程时间轴）。
class _MorningBriefCard extends StatelessWidget {
  const _MorningBriefCard({
    required this.report,
    required this.onSnoozeReminder,
    required this.onCompleteReminder,
  });

  final MorningBriefReport report;
  final ValueChanged<String> onSnoozeReminder;
  final ValueChanged<String> onCompleteReminder;

  static String _hm(DateTime dt) =>
      '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final advisory = report.weatherAdvisory;

    return Container(
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.wb_sunny_outlined, size: 16, color: colors.primary),
              const SizedBox(width: 6),
              Text(
                '今日晨间简报（${report.date.month}/${report.date.day}）',
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (report.conflicts.isNotEmpty)
                Chip(
                  avatar: Icon(Icons.error_outline, size: 15, color: colors.error),
                  label: Text(
                    '日程撞车 ${report.conflicts.length} 处',
                    style: TextStyle(fontSize: 11, color: colors.error),
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              if (advisory != null)
                Chip(
                  avatar: Icon(
                    advisory.needUmbrella
                        ? Icons.umbrella_outlined
                        : Icons.wb_cloudy_outlined,
                    size: 15,
                    color: colors.primary,
                  ),
                  label: Text(
                    advisory.needUmbrella
                        ? '建议带伞 · ${advisory.tempMinC.toStringAsFixed(0)}–${advisory.tempMaxC.toStringAsFixed(0)}°C'
                        : '无需带伞 · ${advisory.tempMinC.toStringAsFixed(0)}–${advisory.tempMaxC.toStringAsFixed(0)}°C',
                    style: const TextStyle(fontSize: 11),
                  ),
                  visualDensity: VisualDensity.compact,
                )
              else
                Chip(
                  label: Text(
                    report.weatherUnavailableReason ?? '离线暂无法获取天气',
                    style: const TextStyle(fontSize: 11),
                  ),
                  visualDensity: VisualDensity.compact,
                ),
            ],
          ),
          if (report.conflicts.isNotEmpty) ...[
            const SizedBox(height: 6),
            for (final c in report.conflicts)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  '⚠️ 「${c.first.title}」(${_hm(c.first.start)}–${_hm(c.first.end)}) 与 '
                  '「${c.second.title}」(${_hm(c.second.start)}–${_hm(c.second.end)}) '
                  '重叠 ${c.overlapMinutes} 分钟',
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.error,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
          if (report.events.isNotEmpty) ...[
            const SizedBox(height: 6),
            for (final ev in report.events)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Row(
                  children: [
                    Text(
                      ev.isAllDay ? '全天' : '${_hm(ev.start)}–${_hm(ev.end)}',
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        ev.title,
                        style: const TextStyle(fontSize: 12),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
          ],
          if (report.overdueReminders.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF3C7).withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.45),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '⏰ 拖延/过期提醒待处理',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFB45309),
                    ),
                  ),
                  const SizedBox(height: 4),
                  for (final r in report.overdueReminders)
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            r.title,
                            style: const TextStyle(fontSize: 12.5),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        TextButton(
                          onPressed: () => onSnoozeReminder(r.reminderId),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                          ),
                          child: const Text('顺延明天', style: TextStyle(fontSize: 11.5)),
                        ),
                        TextButton(
                          onPressed: () => onCompleteReminder(r.reminderId),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                          ),
                          child: const Text('完成', style: TextStyle(fontSize: 11.5)),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 6),
          Text(
            report.summaryText,
            style: TextStyle(fontSize: 12, color: colors.onSurface, height: 1.4),
          ),
        ],
      ),
    );
  }
}

class _ToolCallTile extends StatelessWidget {
  const _ToolCallTile({required this.record});

  final ToolCallRecord record;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                record.isCompleted
                    ? Icons.check_circle_outline
                    : Icons.build_circle_outlined,
                size: 14,
                color: colors.primary,
              ),
              const SizedBox(width: 6),
              Text(
                MessageDisplaySanitizer.friendlyToolLabel(
                  record.tool,
                  completed: record.isCompleted,
                ),
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
            ],
          ),
          if (record.result != null && record.result!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                record.result!,
                style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
      ),
    );
  }
}


/// M5c · 实时语音听写波形与流式预览条。
class _SpeechListeningBar extends StatelessWidget {
  const _SpeechListeningBar({
    required this.partialText,
    required this.level,
    required this.isOnDevice,
    required this.onCancel,
    required this.onDone,
  });

  final String partialText;
  final double level;
  final bool isOnDevice;
  final VoidCallback onCancel;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final barFactors = const [0.45, 0.85, 1.0, 0.72, 0.5];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
      decoration: BoxDecoration(
        color: colors.primaryContainer.withValues(alpha: 0.45),
        border: Border(
          bottom: BorderSide(color: colors.outlineVariant.withValues(alpha: 0.5)),
        ),
      ),
      child: Row(
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              for (final f in barFactors)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 90),
                  width: 3,
                  height: 6 + (level.clamp(0.08, 1.0) * 16 * f),
                  margin: const EdgeInsets.symmetric(horizontal: 1.5),
                  decoration: BoxDecoration(
                    color: colors.primary,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
            ],
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text(
                      '正在聆听...',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colors.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: colors.surface,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        isOnDevice ? '端侧离线识别' : '系统识别',
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontSize: 10,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  partialText.isEmpty ? '请直接说出日程、备忘或问题…' : partialText,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: partialText.isEmpty
                        ? colors.onSurfaceVariant
                        : colors.onSurface,
                  ),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: onCancel,
            child: const Text('取消'),
          ),
          FilledButton.tonal(
            onPressed: onDone,
            child: const Text('完成'),
          ),
        ],
      ),
    );
  }
}

/// M5c · 语音权限拒绝或异常提示横幅。
class _SpeechErrorBanner extends StatelessWidget {
  const _SpeechErrorBanner({
    required this.message,
    required this.needsSettings,
    required this.onOpenSettings,
    required this.onDismiss,
  });

  final String message;
  final bool needsSettings;
  final VoidCallback onOpenSettings;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      color: colors.errorContainer.withValues(alpha: 0.7),
      child: Row(
        children: [
          Icon(Icons.mic_off_outlined, size: 18, color: colors.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(fontSize: 12.5, color: colors.onErrorContainer),
            ),
          ),
          if (needsSettings)
            TextButton(
              onPressed: onOpenSettings,
              child: const Text('去设置'),
            ),
          IconButton(
            tooltip: '关闭提示',
            icon: Icon(Icons.close, size: 16, color: colors.onErrorContainer),
            onPressed: onDismiss,
          ),
        ],
      ),
    );
  }
}


/// M5d · 顶部可点击模式快切胶囊。
class _ModeSwitcherPill extends StatelessWidget {
  const _ModeSwitcherPill({
    super.key,
    required this.mode,
    required this.onTap,
  });

  final InferenceMode mode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (icon, label) = switch (mode) {
      InferenceMode.auto => (Icons.auto_awesome_rounded, '智能协同'),
      InferenceMode.localOnly => (Icons.shield_outlined, '纯本地'),
      InferenceMode.cloudFirst => (Icons.cloud_outlined, '云端优先'),
    };
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: colors.primaryContainer.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: colors.primary.withValues(alpha: 0.25),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: colors.primary),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: colors.primary,
              ),
            ),
            Icon(Icons.keyboard_arrow_down_rounded, size: 14, color: colors.primary),
          ],
        ),
      ),
    );
  }
}

/// M5d · 主对话页空状态欢迎面板 + 2x2 快捷场景卡片。
class _AssistantCockpitHeader extends StatelessWidget {
  const _AssistantCockpitHeader({
    required this.remainingBudget,
    required this.todayExpense,
    required this.shotsCount,
    required this.onTapShots,
    required this.onTapLedger,
  });

  final double remainingBudget;
  final double todayExpense;
  final int shotsCount;
  final VoidCallback onTapShots;
  final VoidCallback onTapLedger;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final over = remainingBudget < 0;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                onTap: onTapLedger,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '本月剩余预算',
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    Text(
                      '¥${remainingBudget.toStringAsFixed(0)}',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: over ? const Color(0xFFD93025) : scheme.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Container(width: 1, height: 24, color: scheme.outlineVariant),
            const SizedBox(width: 12),
            Expanded(
              child: InkWell(
                onTap: onTapLedger,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '今日已花',
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    Text(
                      '¥${todayExpense.toStringAsFixed(0)}',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Container(width: 1, height: 24, color: scheme.outlineVariant),
            const SizedBox(width: 12),
            Expanded(
              child: InkWell(
                onTap: onTapShots,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '本地截忆',
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    Text(
                      '$shotsCount 张',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WelcomeEmptyView extends StatelessWidget {
  const _WelcomeEmptyView({
    required this.mode,
    required this.isBusy,
    required this.onOpenShots,
    required this.onOpenLedger,
    required this.onBudgetPlan,
    required this.onPrivacyQuery,
    required this.onVoiceNote,
    required this.onQuickMemo,
  });

  final InferenceMode mode;
  final bool isBusy;
  final VoidCallback onOpenShots;
  final VoidCallback onOpenLedger;
  final VoidCallback onBudgetPlan;
  final VoidCallback onPrivacyQuery;
  final VoidCallback onVoiceNote;
  final VoidCallback onQuickMemo;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Align(
      alignment: Alignment.topCenter,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.only(left: 2, bottom: 8),
                child: Text(
                  '端云协同 · 隐私与预算对比体验',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Material(
                        color: colors.surface,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: BorderSide(color: colors.outlineVariant),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: isBusy ? null : onPrivacyQuery,
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const Icon(
                                      Icons.verified_user_outlined,
                                      size: 16,
                                      color: Color(0xFF137333),
                                    ),
                                    const SizedBox(width: 5),
                                    Expanded(
                                      child: Text(
                                        '端侧隐私秒查',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.titleSmall
                                            ?.copyWith(
                                              fontWeight: FontWeight.w700,
                                              color: const Color(0xFF137333),
                                            ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '查备用金/门禁 · 0 上传',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Material(
                        color: colors.surface,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: BorderSide(color: colors.outlineVariant),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: isBusy ? null : onBudgetPlan,
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      Icons.route_outlined,
                                      size: 16,
                                      color: colors.primary,
                                    ),
                                    const SizedBox(width: 5),
                                    Expanded(
                                      child: Text(
                                        '端云预算出行',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.titleSmall
                                            ?.copyWith(
                                              fontWeight: FontWeight.w700,
                                              color: colors.primary,
                                            ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '结合截忆攻略 · 不超支校验',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(left: 2, bottom: 10),
                child: Text(
                  '快捷入口',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: _QuickActionCard(
                      icon: Icons.collections_bookmark_outlined,
                      title: '同步截屏相册',
                      subtitle: '离线 OCR 建库 · 语义秒搜',
                      onTap: onOpenShots,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _QuickActionCard(
                      icon: Icons.receipt_long_outlined,
                      title: '拍小票记账',
                      subtitle: '自动填时间地点金额',
                      onTap: onOpenLedger,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: _QuickActionCard(
                      icon: Icons.mic_none_rounded,
                      title: '语音记一笔',
                      subtitle: '随口说出消费或待办',
                      onTap: isBusy ? null : onVoiceNote,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _QuickActionCard(
                      icon: Icons.lock_outline_rounded,
                      title: '记一条私密备忘',
                      subtitle: '证件密码仅存本地 SQLite',
                      onTap: isBusy ? null : onQuickMemo,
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

class _QuickActionCard extends StatelessWidget {
  const _QuickActionCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      color: colors.surface,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: colors.primaryContainer.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 18, color: colors.primary),
              ),
              const SizedBox(height: 10),
              Text(
                title,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 11.5,
                  color: colors.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ComposerAttachmentPreview extends StatelessWidget {
  const _ComposerAttachmentPreview({
    required this.attachments,
    required this.onRemoveAt,
  });

  final List<OcrResult> attachments;
  final ValueChanged<int> onRemoveAt;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Padding(
      key: const Key('composer_attachment_preview'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: SizedBox(
        height: 62,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: attachments.length,
          separatorBuilder: (_, _) => const SizedBox(width: 8),
          itemBuilder: (context, idx) {
            final item = attachments[idx];
            final hasThumb =
                item.imagePath.isNotEmpty && File(item.imagePath).existsSync();
            final previewLine = item.text.trim().isEmpty
                ? '待发送图片'
                : item.text.trim().replaceAll('\n', ' ');

            return Container(
              padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: hasThumb
                        ? Image.file(
                            File(item.imagePath),
                            width: 44,
                            height: 44,
                            fit: BoxFit.cover,
                          )
                        : Container(
                            width: 44,
                            height: 44,
                            color: scheme.primaryContainer.withValues(alpha: 0.45),
                            child: Icon(
                              Icons.image_outlined,
                              size: 20,
                              color: scheme.primary,
                            ),
                          ),
                  ),
                  const SizedBox(width: 8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 140),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          attachments.length > 1 ? '图片 ${idx + 1}' : '待发送截图',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          previewLine,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: Key('composer_attachment_remove_btn_$idx'),
                    tooltip: '移除截图',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close_rounded, size: 16),
                    onPressed: () => onRemoveAt(idx),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _MessageImageGallery extends StatelessWidget {
  const _MessageImageGallery({
    super.key,
    required this.imagePaths,
    required this.isUser,
  });

  final List<String> imagePaths;
  final bool isUser;

  void _openPreview(BuildContext context, String path) {
    if (!File(path).existsSync()) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.black,
        insetPadding: const EdgeInsets.all(16),
        child: Stack(
          children: [
            InteractiveViewer(
              child: Image.file(File(path), fit: BoxFit.contain),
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

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final single = imagePaths.length == 1;
    final w = single ? 156.0 : 82.0;
    final h = single ? 196.0 : 82.0;

    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final path in imagePaths)
          GestureDetector(
            onTap: () => _openPreview(context, path),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: File(path).existsSync()
                  ? Image.file(
                      File(path),
                      width: w,
                      height: h,
                      fit: BoxFit.cover,
                    )
                  : Container(
                      width: w,
                      height: h,
                      color: isUser
                          ? Colors.white.withValues(alpha: 0.18)
                          : scheme.surfaceContainerLow,
                      child: Icon(
                        Icons.image_outlined,
                        color: isUser ? Colors.white : scheme.primary,
                      ),
                    ),
            ),
          ),
      ],
    );
  }
}
