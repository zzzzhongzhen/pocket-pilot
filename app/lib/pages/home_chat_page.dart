import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../models/chat_event.dart';
import '../models/chat_message.dart';
import '../models/local_model_info.dart';
import '../providers/calendar_provider.dart';
import '../providers/chat_provider.dart';
import '../providers/reminder_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/speech_provider.dart';
import '../services/clipboard_intent_detector.dart';
import '../services/deep_link_service.dart';
import '../services/demo_scenario_seeder.dart';
import '../services/message_display_sanitizer.dart';
import '../services/morning_brief_analyzer.dart';
import '../services/ocr_schedule_parser.dart';
import '../widgets/markdown_message_text.dart';
import '../widgets/multi_action_bundle_card.dart';
import '../widgets/pilot_avatar_widget.dart';
import '../widgets/plan_stepper_widget.dart';
import '../widgets/reschedule_diff_card.dart';
import '../widgets/routing_inspector_sheet.dart';
import '../widgets/today_overview_panel.dart';
import 'notes_page.dart';
import 'settings_page.dart';

class HomeChatPage extends ConsumerStatefulWidget {
  const HomeChatPage({super.key});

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

  /// `null` 表示智能自适应（空对话自动展开总览，开聊后自动折叠为单行精简状态条）；
  /// 用户手动点击折叠/展开按钮后尊重用户选择。
  bool? _overviewExpandedOverride;
  DailyWeatherSnapshot? _overviewWeather;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadOverviewWeather();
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
      unawaited(ref.read(calendarProvider.notifier).refresh());
      unawaited(ref.read(reminderProvider.notifier).refresh());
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

  Future<void> _loadOverviewWeather() async {
    if (!mounted) return;
    final mode = ref.read(settingsProvider).inferenceMode;
    if (mode == InferenceMode.localOnly) return;
    try {
      final res = await ref
          .read(briefWeatherClientProvider)
          .fetchDailyWeatherResult();
      if (mounted && res.snapshot != null) {
        setState(() => _overviewWeather = res.snapshot);
      }
    } catch (_) {
      // 首页天气静默降级，不阻断首屏渲染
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

  Future<void> _onSend() async {
    final text = _textController.text.trim();
    if (text.isEmpty) return;
    _textController.clear();
    await ref.read(chatProvider.notifier).sendMessage(text);
    _scrollToBottom();
  }

  @override
  Widget build(BuildContext context) {
    final chatState = ref.watch(chatProvider);
    final speechState = ref.watch(speechProvider);
    final calendarState = ref.watch(calendarProvider);
    final reminderState = ref.watch(reminderProvider);
    final mode = ref.watch(settingsProvider.select((s) => s.inferenceMode));
    final theme = Theme.of(context);

    final now = DateTime.now();
    final todayEvents = calendarState.events
        .where(
          (e) =>
              e.start.year == now.year &&
              e.start.month == now.month &&
              e.start.day == now.day,
        )
        .toList(growable: false);
    final todayConflicts = CalendarConflictDetector.detect(todayEvents).conflicts;
    final avatarMood = speechState.isListening
        ? PilotAvatarMood.listening
        : chatState.isBusy
        ? PilotAvatarMood.thinking
        : (todayConflicts.isNotEmpty || reminderState.overdueCount > 0)
        ? PilotAvatarMood.alert
        : PilotAvatarMood.idle;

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
            _textController.value = TextEditingValue(
              text: merged,
              selection: TextSelection.collapsed(offset: merged.length),
            );
          }
        }
      },
    );

    void openSettings() {
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const SettingsPage()),
      );
    }

    void openNotes([int initialTabIndex = 0]) {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => NotesPage(initialTabIndex: initialTabIndex),
        ),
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
            tooltip: '今日简报',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.wb_sunny_outlined, size: 21),
            onPressed: chatState.isBusy
                ? null
                : () => ref.read(chatProvider.notifier).generateMorningBrief(),
          ),
          IconButton(
            tooltip: '日程与记忆',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.calendar_month_outlined, size: 21),
            onPressed: openNotes,
          ),
          IconButton(
            tooltip: '设置',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.tune_rounded, size: 21),
            onPressed: openSettings,
          ),
          IconButton(
            tooltip: '新建对话',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.add_comment_outlined, size: 20),
            onPressed: () => ref.read(chatProvider.notifier).startNewThread(),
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
            TodayOverviewPanel(
              mode: mode,
              mood: avatarMood,
              speechLevel: speechState.level,
              todayEvents: todayEvents,
              conflicts: todayConflicts,
              pendingReminderCount: reminderState.pendingCount,
              overdueReminderCount: reminderState.overdueCount,
              weather: mode == InferenceMode.localOnly ? null : _overviewWeather,
              collapsed: !(_overviewExpandedOverride ?? chatState.messages.isEmpty),
              onToggleCollapse: () {
                final currentlyExpanded =
                    _overviewExpandedOverride ?? chatState.messages.isEmpty;
                setState(() => _overviewExpandedOverride = !currentlyExpanded);
              },
              onTapBrief: () {
                if (!chatState.isBusy) {
                  ref.read(chatProvider.notifier).generateMorningBrief();
                }
              },
              onTapSchedule: () => openNotes(0),
              onTapReminders: () => openNotes(3),
              onResolveConflicts: chatState.isBusy
                  ? null
                  : () => ref
                        .read(chatProvider.notifier)
                        .sendMessage(
                          DemoScenarioSeeder.highlightReschedulePrompt,
                        ),
            ),
            Expanded(
              child: chatState.messages.isEmpty
                  ? _WelcomeEmptyView(
                      mode: mode,
                      isBusy: chatState.isBusy,
                      onMorningBrief: () => ref
                          .read(chatProvider.notifier)
                          .generateMorningBrief(),
                      onSmartReschedule: () => ref
                          .read(chatProvider.notifier)
                          .sendMessage(
                            DemoScenarioSeeder.highlightReschedulePrompt,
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
                      onScreenshotOcr: () => ref
                          .read(chatProvider.notifier)
                          .importScreenshotForOcr(),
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
                      tooltip: '离线截图识别',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        Icons.image_outlined,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      onPressed: chatState.isBusy
                          ? null
                          : () => ref
                                .read(chatProvider.notifier)
                                .importScreenshotForOcr(),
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
            if (!isUser && message.pendingApproval != null)
              if (message.pendingApproval!.event.kind ==
                  ActionRequiredKind.batchRescheduleApproval)
                RescheduleDiffCard(
                  approval: message.pendingApproval!,
                  onApprove: onBatchRescheduleApprove,
                  onCancel: () => onApprovalDecision(false),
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
            if (!isUser && message.recalledMemories.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final mem in message.recalledMemories.take(2))
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: colors.primaryContainer.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '🧠 已结合记忆：${mem.length > 22 ? '${mem.substring(0, 22)}…' : mem}',
                          style: TextStyle(
                            fontSize: 11,
                            color: colors.primary,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            if (!isUser &&
                (message.source != null ||
                    message.isStopped ||
                    message.routeReason != null ||
                    message.recalledMemories.isNotEmpty ||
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
class _WelcomeEmptyView extends StatelessWidget {
  const _WelcomeEmptyView({
    required this.mode,
    required this.isBusy,
    required this.onMorningBrief,
    required this.onSmartReschedule,
    required this.onPrivacyQuery,
    required this.onVoiceNote,
    required this.onScreenshotOcr,
    required this.onQuickMemo,
  });

  final InferenceMode mode;
  final bool isBusy;
  final VoidCallback onMorningBrief;
  final VoidCallback onSmartReschedule;
  final VoidCallback onPrivacyQuery;
  final VoidCallback onVoiceNote;
  final VoidCallback onScreenshotOcr;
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
                  '端云协同 · 30 秒对比体验',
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
                        color: theme.brightness == Brightness.dark
                            ? const Color(0xFF0F766E).withValues(alpha: 0.2)
                            : const Color(0xFFECFDF5),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: BorderSide(
                            color: const Color(
                              0xFF0F766E,
                            ).withValues(alpha: 0.35),
                          ),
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
                                      Icons.verified_user_rounded,
                                      size: 16,
                                      color: Color(0xFF0F766E),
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
                                              color: const Color(0xFF0F766E),
                                            ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '查门禁/WiFi · 0 字节上传',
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
                        color: colors.primaryContainer.withValues(alpha: 0.55),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: BorderSide(
                            color: colors.primary.withValues(alpha: 0.35),
                          ),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: isBusy ? null : onSmartReschedule,
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      Icons.auto_fix_high_rounded,
                                      size: 16,
                                      color: colors.primary,
                                    ),
                                    const SizedBox(width: 5),
                                    Expanded(
                                      child: Text(
                                        '端云智能重排',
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
                                  '0 冲突验算 · 刷新时间轴',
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
                  '快捷行动',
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
                      icon: Icons.wb_sunny_outlined,
                      title: '今日晨间简报',
                      subtitle: '排雷日程冲突与带伞提醒',
                      onTap: isBusy ? null : onMorningBrief,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _QuickActionCard(
                      icon: Icons.mic_none_rounded,
                      title: '语音记日程',
                      subtitle: '随口说出安排实时转文字',
                      onTap: isBusy ? null : onVoiceNote,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: _QuickActionCard(
                      icon: Icons.image_outlined,
                      title: '截图析日程',
                      subtitle: '离线识别并查重落系统日历',
                      onTap: isBusy ? null : onScreenshotOcr,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _QuickActionCard(
                      icon: Icons.lock_outline_rounded,
                      title: '记一条备忘',
                      subtitle: '证件密码提示仅存本地库',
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
