import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../models/user_memory.dart';
import '../providers/memory_provider.dart';
import '../providers/notes_provider.dart';

/// M2/M3 双 Tab 页面：左侧「私人备忘」（仅本地），右侧「长期记忆」（可查看/编辑/删除）。
class NotesPage extends ConsumerStatefulWidget {
  const NotesPage({super.key});

  @override
  ConsumerState<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends ConsumerState<NotesPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController = TabController(length: 2, vsync: this);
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
    final isNotesTab = _tabController.index == 0;

    return Scaffold(
      appBar: AppBar(
        title: const Text('本地备忘与长期记忆'),
        bottom: TabBar(
          controller: _tabController,
          tabs: const [
            Tab(icon: Icon(Icons.lock_outline, size: 18), text: '私人备忘'),
            Tab(icon: Icon(Icons.psychology_outlined, size: 18), text: '长期记忆'),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: isNotesTab ? _showAddNoteDialog : _showAddMemoryDialog,
        icon: const Icon(Icons.add),
        label: Text(isNotesTab ? '记一条' : '加记忆'),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _buildNotesTab(context),
          _buildMemoriesTab(context),
        ],
      ),
    );
  }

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
