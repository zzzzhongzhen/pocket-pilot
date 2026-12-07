import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../models/calendar_event.dart';
import '../models/user_memory.dart';
import '../providers/calendar_provider.dart';
import '../providers/memory_provider.dart';
import '../providers/notes_provider.dart';

/// M2/M3/M4a 三 Tab 行动与记忆页：近期日程（iOS EventKit）/ 私人备忘 / 长期记忆。
class NotesPage extends ConsumerStatefulWidget {
  const NotesPage({super.key, this.initialTabIndex = 0});

  final int initialTabIndex;

  @override
  ConsumerState<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends ConsumerState<NotesPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController = TabController(
    length: 3,
    initialIndex: widget.initialTabIndex.clamp(0, 2),
    vsync: this,
  );
  final TextEditingController _noteSearchCtrl = TextEditingController();
  final TextEditingController _memSearchCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _tabController.addListener(_onTabChanged);
  }

  void _onTabChanged() {
    if (!_tabController.indexIsChanging && mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    _noteSearchCtrl.dispose();
    _memSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _showAddCalendarEventDialog() async {
    final draft = await showDialog<CalendarEventDraft>(
      context: context,
      builder: (_) => const _AddCalendarEventDialog(),
    );
    if (!mounted || draft == null) return;
    await ref.read(calendarProvider.notifier).createEvent(
      draft,
      idempotencyKey:
          'manual_${draft.title.hashCode}_${draft.start.millisecondsSinceEpoch}',
    );
  }

  Future<void> _showAddNoteDialog() async {
    final result = await showDialog<({String content, List<String> tags})>(
      context: context,
      builder: (_) => const _AddNoteDialog(),
    );
    if (!mounted || result == null) return;
    await ref.read(notesProvider.notifier).addNote(
      content: result.content,
      tags: result.tags,
    );
  }

  Future<void> _showAddMemoryDialog() async {
    final result = await showDialog<
        ({MemoryCategory category, String content, bool isPrivate})>(
      context: context,
      builder: (_) => const _AddMemoryDialog(),
    );
    if (!mounted || result == null) return;
    await ref.read(memoryProvider.notifier).addManualMemory(
      category: result.category,
      content: result.content,
      isPrivate: result.isPrivate,
    );
  }

  Future<void> _showEditMemoryDialog(UserMemory memory) async {
    final nextText = await showDialog<String>(
      context: context,
      builder: (_) => _EditMemoryDialog(memory: memory),
    );
    if (!mounted || nextText == null || nextText.isEmpty) return;
    await ref.read(memoryProvider.notifier).updateMemory(memory.id, nextText);
  }

  @override
  Widget build(BuildContext context) {
    final tabIdx = _tabController.index;
    final calState = ref.watch(calendarProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('行动与记忆'),
        actions: [
          if (tabIdx == 0)
            IconButton(
              tooltip: '刷新日程',
              icon: const Icon(Icons.refresh_rounded),
              onPressed: () => ref.read(calendarProvider.notifier).refresh(),
            ),
        ],
        bottom: TabBar(
          controller: _tabController,
          tabs: const [
            Tab(icon: Icon(Icons.event_note_outlined, size: 18), text: '近期日程'),
            Tab(icon: Icon(Icons.lock_outline, size: 18), text: '私人备忘'),
            Tab(icon: Icon(Icons.psychology_outlined, size: 18), text: '长期记忆'),
          ],
        ),
      ),
      floatingActionButton: switch (tabIdx) {
        0 =>
          calState.permissionStatus.isGranted
              ? FloatingActionButton.extended(
                  onPressed: _showAddCalendarEventDialog,
                  icon: const Icon(Icons.add),
                  label: const Text('记日程'),
                )
              : null,
        1 => FloatingActionButton.extended(
            onPressed: _showAddNoteDialog,
            icon: const Icon(Icons.add),
            label: const Text('记一条'),
          ),
        _ => FloatingActionButton.extended(
            onPressed: _showAddMemoryDialog,
            icon: const Icon(Icons.add),
            label: const Text('加记忆'),
          ),
      },
      body: TabBarView(
        controller: _tabController,
        children: [
          _buildCalendarTab(context),
          _buildNotesTab(context),
          _buildMemoriesTab(context),
        ],
      ),
    );
  }

  Widget _buildCalendarTab(BuildContext context) {
    final calState = ref.watch(calendarProvider);
    final notifier = ref.read(calendarProvider.notifier);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    if (calState.isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (!calState.permissionStatus.isGranted) {
      final isDenied = calState.needsSettingsGuidance;
      final isUnsupported =
          calState.permissionStatus == CalendarPermissionStatus.unsupported;
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isUnsupported
                    ? Icons.phone_iphone_outlined
                    : Icons.event_busy_outlined,
                size: 48,
                color: colors.onSurfaceVariant,
              ),
              const SizedBox(height: 12),
              Text(
                isUnsupported
                    ? '当前平台暂不支持系统日历（本期仅支持 iOS EventKit）'
                    : isDenied
                    ? '日历权限未开启，无法读取或写入系统日程'
                    : '需要日历权限以同步近 7 天日程',
                textAlign: TextAlign.center,
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 8),
              Text(
                isUnsupported
                    ? '私人备忘与长期记忆仍可正常使用。'
                    : 'PocketPilot 仅在手机本地读取日程，云端规划也只会脱敏传输空闲时间段。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              if (!isUnsupported)
                FilledButton.icon(
                  onPressed: isDenied
                      ? () => notifier.openSystemSettings()
                      : () => notifier.requestPermissionAndRefresh(),
                  icon: Icon(isDenied ? Icons.settings_outlined : Icons.check),
                  label: Text(isDenied ? '前往系统设置' : '授权日历权限'),
                ),
            ],
          ),
        ),
      );
    }

    if (calState.events.isEmpty) {
      return Center(
        child: Text(
          '未来 7 天暂无系统日历事项\n点击右下角「记日程」可测试写入 iOS 日历',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
      );
    }

    return ListView.separated(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 80),
      itemCount: calState.events.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final item = calState.events[index];
        final timeRange = item.isAllDay
            ? '${_formatDate(item.start)} · 全天'
            : '${_formatDate(item.start)} ${_formatHm(item.start)}–${_formatHm(item.end)}';
        return Card(
          child: ListTile(
            leading: Icon(Icons.event_rounded, color: colors.primary),
            title: Text(item.title),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(timeRange),
                if (item.location != null && item.location!.isNotEmpty)
                  Text(
                    '地点：${item.location}',
                    style: theme.textTheme.bodySmall,
                  ),
              ],
            ),
            trailing: IconButton(
              tooltip: '删除日程',
              icon: const Icon(Icons.delete_outline),
              onPressed: () => notifier.deleteEvent(item.eventId),
            ),
          ),
        );
      },
    );
  }

  static String _formatDate(DateTime dt) =>
      '${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';

  static String _formatHm(DateTime dt) =>
      '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

  Widget _buildNotesTab(BuildContext context) {
    final notesState = ref.watch(notesProvider);
    final theme = Theme.of(context);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: TextField(
            controller: _noteSearchCtrl,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              hintText: '本地搜索备忘内容或标签...',
              border: const OutlineInputBorder(),
              isDense: true,
              suffixIcon: _noteSearchCtrl.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _noteSearchCtrl.clear();
                        ref.read(notesProvider.notifier).loadNotes(query: '');
                        setState(() {});
                      },
                    ),
            ),
            onChanged: (value) {
              setState(() {});
              ref.read(notesProvider.notifier).loadNotes(query: value);
            },
          ),
        ),
        Expanded(
          child: notesState.isLoading
              ? const Center(child: CircularProgressIndicator())
              : notesState.notes.isEmpty
              ? Center(
                  child: Text(
                    '暂无本地私人备忘\n（数据仅保存在手机本地 SQLite，绝不上传云端）',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              : ListView.separated(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 80),
                  itemCount: notesState.notes.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final note = notesState.notes[index];
                    return Card(
                      child: ListTile(
                        title: Text(note.content),
                        subtitle: note.tags.isEmpty
                            ? null
                            : Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: Wrap(
                                  spacing: 6,
                                  children: [
                                    for (final tag in note.tags)
                                      Chip(
                                        label: Text(
                                          tag,
                                          style: const TextStyle(fontSize: 11),
                                        ),
                                        visualDensity: VisualDensity.compact,
                                      ),
                                  ],
                                ),
                              ),
                        trailing: IconButton(
                          tooltip: '删除',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () =>
                              ref.read(notesProvider.notifier).deleteNote(note.id),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildMemoriesTab(BuildContext context) {
    final memState = ref.watch(memoryProvider);
    final theme = Theme.of(context);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: TextField(
            controller: _memSearchCtrl,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              hintText: '搜索 AI 记住的偏好、习惯、地点...',
              border: const OutlineInputBorder(),
              isDense: true,
              suffixIcon: _memSearchCtrl.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _memSearchCtrl.clear();
                        ref.read(memoryProvider.notifier).loadMemories(query: '');
                        setState(() {});
                      },
                    ),
            ),
            onChanged: (value) {
              setState(() {});
              ref.read(memoryProvider.notifier).loadMemories(query: value);
            },
          ),
        ),
        Expanded(
          child: memState.isLoading
              ? const Center(child: CircularProgressIndicator())
              : memState.memories.isEmpty
              ? Center(
                  child: Text(
                    '暂无长期记忆\n日常对话提到“我住南山”“不吃海鲜”会自动沉淀到这里',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              : ListView.separated(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 80),
                  itemCount: memState.memories.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final mem = memState.memories[index];
                    return Card(
                      child: ListTile(
                        onTap: () => _showEditMemoryDialog(mem),
                        leading: Chip(
                          label: Text(
                            mem.categoryLabel,
                            style: const TextStyle(fontSize: 11),
                          ),
                          visualDensity: VisualDensity.compact,
                        ),
                        title: Text(mem.content),
                        subtitle: Text(
                          mem.isPrivate
                              ? '隐私记忆 · 仅本地 RAG 召回'
                              : '可参与端云个性化建议（点击可编辑）',
                          style: const TextStyle(fontSize: 12),
                        ),
                        trailing: IconButton(
                          tooltip: '删除',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () =>
                              ref.read(memoryProvider.notifier).deleteMemory(mem.id),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// 独立 StatefulWidget 弹窗：确保 TextEditingController 在退场动画彻底结束后由框架安全 dispose。
class _AddNoteDialog extends StatefulWidget {
  const _AddNoteDialog();

  @override
  State<_AddNoteDialog> createState() => _AddNoteDialogState();
}

class _AddNoteDialogState extends State<_AddNoteDialog> {
  final TextEditingController _contentCtrl = TextEditingController();
  final TextEditingController _tagsCtrl = TextEditingController();

  @override
  void dispose() {
    _contentCtrl.dispose();
    _tagsCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('新增本地私人备忘'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _contentCtrl,
            maxLines: 3,
            decoration: const InputDecoration(
              hintText: '例如：社保卡在书房第二个抽屉',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _tagsCtrl,
            decoration: const InputDecoration(
              hintText: '标签（可选，逗号分隔，如：证件,居家）',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            final content = _contentCtrl.text.trim();
            if (content.isEmpty) {
              Navigator.of(context).pop();
              return;
            }
            final tags = _tagsCtrl.text
                .split(RegExp(r'[,，]'))
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)
                .toList();
            Navigator.of(context).pop((content: content, tags: tags));
          },
          child: const Text('仅存本地'),
        ),
      ],
    );
  }
}

class _AddMemoryDialog extends StatefulWidget {
  const _AddMemoryDialog();

  @override
  State<_AddMemoryDialog> createState() => _AddMemoryDialogState();
}

class _AddMemoryDialogState extends State<_AddMemoryDialog> {
  final TextEditingController _contentCtrl = TextEditingController();
  MemoryCategory _selectedCategory = MemoryCategory.preference;
  bool _isPrivate = false;

  @override
  void dispose() {
    _contentCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('新增长期记忆'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButtonFormField<MemoryCategory>(
            initialValue: _selectedCategory,
            decoration: const InputDecoration(
              labelText: '分类',
              border: OutlineInputBorder(),
              isDense: true,
            ),
            items: const [
              DropdownMenuItem(value: MemoryCategory.preference, child: Text('偏好 / 忌口')),
              DropdownMenuItem(value: MemoryCategory.habit, child: Text('固定习惯')),
              DropdownMenuItem(value: MemoryCategory.residence, child: Text('居住 / 地点')),
              DropdownMenuItem(value: MemoryCategory.contact, child: Text('亲友偏好')),
              DropdownMenuItem(value: MemoryCategory.fact, child: Text('其他事实')),
            ],
            onChanged: (v) {
              if (v != null) setState(() => _selectedCategory = v);
            },
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _contentCtrl,
            maxLines: 2,
            decoration: const InputDecoration(
              hintText: '例如：不吃海鲜 / 周二四晚上固定健身',
              border: OutlineInputBorder(),
            ),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('标记为隐私（绝不传云端）', style: TextStyle(fontSize: 13)),
            value: _isPrivate,
            onChanged: (v) => setState(() => _isPrivate = v ?? false),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            final content = _contentCtrl.text.trim();
            if (content.isEmpty) {
              Navigator.of(context).pop();
              return;
            }
            Navigator.of(context).pop((
              category: _selectedCategory,
              content: content,
              isPrivate: _isPrivate,
            ));
          },
          child: const Text('保存记忆'),
        ),
      ],
    );
  }
}

class _EditMemoryDialog extends StatefulWidget {
  const _EditMemoryDialog({required this.memory});

  final UserMemory memory;

  @override
  State<_EditMemoryDialog> createState() => _EditMemoryDialogState();
}

class _EditMemoryDialogState extends State<_EditMemoryDialog> {
  late final TextEditingController _contentCtrl = TextEditingController(
    text: widget.memory.content,
  );

  @override
  void dispose() {
    _contentCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('编辑记忆（${widget.memory.categoryLabel}）'),
      content: TextField(
        controller: _contentCtrl,
        maxLines: 3,
        decoration: const InputDecoration(border: OutlineInputBorder()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_contentCtrl.text.trim()),
          child: const Text('更新'),
        ),
      ],
    );
  }
}

class _AddCalendarEventDialog extends StatefulWidget {
  const _AddCalendarEventDialog();

  @override
  State<_AddCalendarEventDialog> createState() =>
      _AddCalendarEventDialogState();
}

class _AddCalendarEventDialogState extends State<_AddCalendarEventDialog> {
  final TextEditingController _titleCtrl = TextEditingController();
  final TextEditingController _locationCtrl = TextEditingController();
  late DateTime _start = _defaultNextHour();
  late DateTime _end = _defaultNextHour().add(const Duration(hours: 1));

  static DateTime _defaultNextHour() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day, now.hour + 1);
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _locationCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('新增系统日历事项'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _titleCtrl,
              decoration: const InputDecoration(
                labelText: '日程标题',
                hintText: '例如：产品需求评审',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _locationCtrl,
              decoration: const InputDecoration(
                labelText: '地点（可选）',
                hintText: '例如：3楼会议室',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                const Icon(Icons.schedule, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${_start.month}/${_start.day} '
                    '${_start.hour.toString().padLeft(2, '0')}:'
                    '${_start.minute.toString().padLeft(2, '0')} – '
                    '${_end.hour.toString().padLeft(2, '0')}:'
                    '${_end.minute.toString().padLeft(2, '0')}',
                  ),
                ),
                TextButton(
                  onPressed: () {
                    setState(() {
                      _start = _start.add(const Duration(hours: 1));
                      _end = _end.add(const Duration(hours: 1));
                    });
                  },
                  child: const Text('+1小时'),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            final title = _titleCtrl.text.trim();
            if (title.isEmpty) return;
            Navigator.of(context).pop(
              CalendarEventDraft(
                title: title,
                start: _start,
                end: _end,
                location: _locationCtrl.text.trim().isEmpty
                    ? null
                    : _locationCtrl.text.trim(),
              ),
            );
          },
          child: const Text('写入日历'),
        ),
      ],
    );
  }
}
