import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../models/chat_message.dart';
import '../models/local_model_info.dart';
import '../providers/chat_provider.dart';
import '../providers/settings_provider.dart';
import 'notes_page.dart';
import 'settings_page.dart';

class HomeChatPage extends ConsumerStatefulWidget {
  const HomeChatPage({super.key});

  @override
  ConsumerState<HomeChatPage> createState() => _HomeChatPageState();
}

class _HomeChatPageState extends ConsumerState<HomeChatPage> {
  final TextEditingController _textController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _textController.dispose();
    _scrollController.dispose();
    super.dispose();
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
    final mode = ref.watch(settingsProvider.select((s) => s.inferenceMode));
    final theme = Theme.of(context);

    ref.listen<int>(
      chatProvider.select((s) => s.messages.isEmpty ? 0 : s.messages.last.text.length),
      (_, _) => _scrollToBottom(),
    );

    void openSettings() {
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const SettingsPage()),
      );
    }

    void openNotes() {
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const NotesPage()),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('PocketPilot'),
            Text(
              switch (mode) {
                InferenceMode.auto => '智能端云协同模式',
                InferenceMode.localOnly => '仅本地隐私模式',
                InferenceMode.cloudFirst => '云端协同模式',
              },
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        actions: [
          _StatusChip(connectionState: chatState.connectionState),
          IconButton(
            tooltip: '日程与记忆',
            icon: const Icon(Icons.calendar_month_outlined),
            onPressed: openNotes,
          ),
          IconButton(
            tooltip: '设置',
            icon: const Icon(Icons.tune_rounded),
            onPressed: openSettings,
          ),
          IconButton(
            tooltip: '新建对话',
            icon: const Icon(Icons.add_comment_outlined),
            onPressed: () => ref.read(chatProvider.notifier).startNewThread(),
          ),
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
            Expanded(
              child: chatState.messages.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Text(
                          '试试问我：“今天几号？深圳天气怎么样？”',
                          style: theme.textTheme.bodyLarge?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollController,
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 20),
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
                        );
                      },
                    ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _textController,
                      enabled: !chatState.isBusy,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _onSend(),
                      decoration: const InputDecoration(
                        hintText: '说点什么，或安排今天的行程...',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (chatState.isBusy)
                    FilledButton.tonalIcon(
                      onPressed: () => ref.read(chatProvider.notifier).stop(),
                      icon: const Icon(Icons.stop_circle_outlined),
                      label: const Text('停止'),
                    )
                  else
                    FilledButton.icon(
                      onPressed: _onSend,
                      icon: const Icon(Icons.send_rounded),
                      label: const Text('发送'),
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
  });

  final ChatMessage message;
  final VoidCallback onGoDownloadModel;
  final VoidCallback onSaveNoteDraft;
  final ValueChanged<bool> onApprovalDecision;

  @override
  Widget build(BuildContext context) {
    final isUser = message.role == ChatRole.user;
    final colors = Theme.of(context).colorScheme;

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.84,
        ),
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: isUser ? colors.primaryContainer : colors.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final tool in message.toolCalls) _ToolCallTile(record: tool),
            if (message.text.isNotEmpty)
              SelectableText(
                message.text,
                style: TextStyle(
                  color: isUser ? colors.onPrimaryContainer : colors.onSurface,
                  height: 1.45,
                ),
              )
            else if (message.isStreaming)
              Text(
                '正在思考...',
                style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13),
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
            if (!isUser && message.pendingApproval != null)
              _ApprovalActionCard(
                approval: message.pendingApproval!,
                onDecision: onApprovalDecision,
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
                    message.recalledMemories.isNotEmpty))
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  _buildFooterText(message),
                  style: TextStyle(
                    fontSize: 11,
                    color: colors.onSurfaceVariant,
                  ),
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
                record.isCompleted ? '已调用 ${record.tool}' : '正在调用 ${record.tool}...',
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
