import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../config/app_config.dart';
import '../models/calendar_event.dart';
import '../models/local_model_info.dart';
import '../models/reminder_item.dart';
import '../providers/calendar_provider.dart';
import '../providers/ledger_provider.dart';
import '../providers/memory_provider.dart';
import '../providers/notes_provider.dart';
import '../providers/reminder_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/shots_provider.dart';
import '../providers/speech_provider.dart';
import '../services/demo_scenario_seeder.dart';
import '../services/local_llm_chat_engine.dart';
import '../services/local_quality_benchmark.dart';
import '../services/speech_repository.dart';

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    final theme = Theme.of(context);

    final totalMb = (settings.totalDownloadedBytes / (1024 * 1024))
        .toStringAsFixed(1);

    return Scaffold(
      appBar: AppBar(title: const Text('设置与端侧模型')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('推理模式（端云开关）', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Card(
            child: RadioGroup<InferenceMode>(
              groupValue: settings.inferenceMode,
              onChanged: (v) {
                if (v != null) notifier.setInferenceMode(v);
              },
              child: const Column(
                children: [
                  RadioListTile<InferenceMode>(
                    title: Text('智能自动路由（M3 推荐）'),
                    subtitle: Text('L1 隐私强锁端侧 + L2 复杂度自动分流，并启用离线混合 RAG'),
                    value: InferenceMode.auto,
                  ),
                  Divider(height: 1),
                  RadioListTile<InferenceMode>(
                    title: Text('优先云端（M1）'),
                    subtitle: Text('通过 FastAPI SSE 调用云端大模型与实时工具（支持断网续传）'),
                    value: InferenceMode.cloudFirst,
                  ),
                  Divider(height: 1),
                  RadioListTile<InferenceMode>(
                    title: Text('仅本地隐私模式（M2）'),
                    subtitle: Text('全程在手机离线运行 GGUF 模型，数据绝不出端'),
                    value: InferenceMode.localOnly,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('离线 GGUF 模型管理', style: theme.textTheme.titleMedium),
              Text(
                '已占空间：$totalMb MB',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final spec in LocalModelCatalog.chatModels)
            _ModelCard(
              record: settings.models[spec.id]!,
              selectable: true,
              isSelected: settings.selectedModelId == spec.id,
              onSelect: () => notifier.selectModel(spec.id),
              onDownload: () => notifier.downloadModel(spec.id),
              onCancel: () => notifier.cancelDownload(spec.id),
              onDelete: () => notifier.deleteModel(spec.id),
            ),
          const SizedBox(height: 12),
          Text('离线 RAG 语义向量模型（Embedding）', style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            '下载后离线 RAG 将自动切换为真实中文句向量检索（未下载时优雅降级为字符 N-gram 哈希检索）',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          for (final spec in LocalModelCatalog.embeddingModels)
            _ModelCard(
              record: settings.models[spec.id]!,
              selectable: false,
              isSelected: false,
              onSelect: null,
              onDownload: () => notifier.downloadModel(spec.id),
              onCancel: () => notifier.cancelDownload(spec.id),
              onDelete: () => notifier.deleteModel(spec.id),
            ),
          const SizedBox(height: 16),
          Text('端侧质量诊断', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          const _LocalQualityBenchmarkCard(),
          const SizedBox(height: 16),
          Text('系统权限检查', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          const _PermissionsCard(),
          const SizedBox(height: 12),
          Card(
            child: ListTile(
              leading: const Icon(Icons.cloud_outlined),
              title: const Text('当前云端后端地址'),
              subtitle: Text(
                '${AppConfig.apiBaseUrl}\n'
                '（iPhone 真机需用 --dart-define=API_BASE_URL=http://<Mac局域网IP>:8000 启动）',
                style: theme.textTheme.bodySmall,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text('演示剧本沙箱', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          const _DemoScenarioCard(),
        ],
      ),
    );
  }
}

class _PermissionsCard extends ConsumerStatefulWidget {
  const _PermissionsCard();

  @override
  ConsumerState<_PermissionsCard> createState() => _PermissionsCardState();
}

class _PermissionsCardState extends ConsumerState<_PermissionsCard> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(speechProvider.notifier).refreshPermission();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final calState = ref.watch(calendarProvider);
    final notifier = ref.read(calendarProvider.notifier);
    final status = calState.permissionStatus;
    final remState = ref.watch(reminderProvider);
    final remNotifier = ref.read(reminderProvider.notifier);
    final remStatus = remState.permissionStatus;
    final speechState = ref.watch(speechProvider);
    final speechNotifier = ref.read(speechProvider.notifier);
    final speechStatus = speechState.permissionStatus;
    final colors = Theme.of(context).colorScheme;

    return Card(
      child: Column(
        children: [
          ListTile(
            leading: Icon(
              Icons.calendar_month_outlined,
              color: status.isGranted ? colors.primary : colors.onSurfaceVariant,
            ),
            title: const Text('系统日历（iOS EventKit）'),
            subtitle: Text(status.displayLabel),
            trailing: switch (status) {
              CalendarPermissionStatus.granted => IconButton(
                tooltip: '刷新状态',
                icon: const Icon(Icons.refresh_rounded),
                onPressed: () => notifier.refresh(),
              ),
              CalendarPermissionStatus.notDetermined => FilledButton.tonal(
                onPressed: () => notifier.requestPermissionAndRefresh(),
                child: const Text('去授权'),
              ),
              CalendarPermissionStatus.denied ||
              CalendarPermissionStatus.restricted => TextButton(
                onPressed: () => notifier.openSystemSettings(),
                child: const Text('去设置'),
              ),
              CalendarPermissionStatus.unsupported => const SizedBox.shrink(),
            },
          ),
          const Divider(height: 1),
          ListTile(
            leading: Icon(
              Icons.check_circle_outline_rounded,
              color: remStatus.isGranted
                  ? colors.primary
                  : colors.onSurfaceVariant,
            ),
            title: const Text('系统提醒事项（iOS Reminders）'),
            subtitle: Text(remStatus.displayLabel),
            trailing: switch (remStatus) {
              ReminderPermissionStatus.granted => IconButton(
                tooltip: '刷新状态',
                icon: const Icon(Icons.refresh_rounded),
                onPressed: () => remNotifier.refresh(),
              ),
              ReminderPermissionStatus.notDetermined => FilledButton.tonal(
                onPressed: () => remNotifier.requestPermissionAndRefresh(),
                child: const Text('去授权'),
              ),
              ReminderPermissionStatus.denied ||
              ReminderPermissionStatus.restricted => TextButton(
                onPressed: () => remNotifier.openSystemSettings(),
                child: const Text('去设置'),
              ),
              ReminderPermissionStatus.unsupported => const SizedBox.shrink(),
            },
          ),
          const Divider(height: 1),
          ListTile(
            leading: Icon(
              Icons.mic_none_rounded,
              color: speechStatus.isGranted
                  ? colors.primary
                  : colors.onSurfaceVariant,
            ),
            title: const Text('语音识别与麦克风（iOS Speech）'),
            subtitle: Text(speechStatus.displayLabel),
            trailing: switch (speechStatus) {
              SpeechPermissionStatus.granted => IconButton(
                tooltip: '刷新状态',
                icon: const Icon(Icons.refresh_rounded),
                onPressed: () => speechNotifier.refreshPermission(),
              ),
              SpeechPermissionStatus.notDetermined => FilledButton.tonal(
                onPressed: () => speechNotifier.requestPermission(),
                child: const Text('去授权'),
              ),
              SpeechPermissionStatus.denied ||
              SpeechPermissionStatus.restricted => TextButton(
                onPressed: () => speechNotifier.openSystemSettings(),
                child: const Text('去设置'),
              ),
              SpeechPermissionStatus.unsupported => const SizedBox.shrink(),
            },
          ),
        ],
      ),
    );
  }
}

class _ModelCard extends StatelessWidget {
  const _ModelCard({
    required this.record,
    required this.selectable,
    required this.isSelected,
    required this.onSelect,
    required this.onDownload,
    required this.onCancel,
    required this.onDelete,
  });

  final LocalModelRecord record;
  final bool selectable;
  final bool isSelected;
  final VoidCallback? onSelect;
  final VoidCallback onDownload;
  final VoidCallback onCancel;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final spec = record.spec;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: isSelected ? colors.primary : colors.outlineVariant,
          width: isSelected ? 1.5 : 1,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onSelect,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      spec.displayName,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Chip(
                    label: Text(spec.badge, style: const TextStyle(fontSize: 11)),
                    visualDensity: VisualDensity.compact,
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                spec.description,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 10),
              if (record.status == ModelDownloadStatus.downloading) ...[
                LinearProgressIndicator(value: record.progress),
                const SizedBox(height: 6),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '下载中 ${(record.progress * 100).toStringAsFixed(1)}%',
                      style: theme.textTheme.bodySmall,
                    ),
                    TextButton(
                      onPressed: onCancel,
                      child: const Text('取消'),
                    ),
                  ],
                ),
              ] else if (record.status == ModelDownloadStatus.ready) ...[
                Row(
                  children: [
                    Icon(Icons.check_circle, size: 16, color: colors.primary),
                    const SizedBox(width: 6),
                    Text(
                      !selectable
                          ? '已就绪 · 离线语义检索已启用'
                          : (isSelected ? '已就绪 · 当前选用' : '已就绪（点击选用）'),
                      style: TextStyle(color: colors.primary, fontSize: 13),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: onDelete,
                      icon: const Icon(Icons.delete_outline, size: 18),
                      label: const Text('清理'),
                    ),
                  ],
                ),
              ] else ...[
                if (record.downloadedBytes > 0) ...[
                  LinearProgressIndicator(value: record.progress),
                  const SizedBox(height: 6),
                ],
                if (record.errorMessage != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      record.errorMessage!,
                      style: TextStyle(color: colors.error, fontSize: 12),
                    ),
                  ),
                Row(
                  children: [
                    Text(
                      record.downloadedBytes > 0
                          ? '已缓存 ${(record.downloadedBytes / (1024 * 1024)).toStringAsFixed(1)} MB（支持断点续传）'
                          : '预计体积 ${spec.formattedSize}',
                      style: theme.textTheme.bodySmall,
                    ),
                    const Spacer(),
                    FilledButton.tonalIcon(
                      onPressed: onDownload,
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: Text(
                        record.downloadedBytes > 0
                            ? '继续下载'
                            : (record.status == ModelDownloadStatus.error
                                  ? '重试下载'
                                  : '下载'),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}


/// M5b/M5d · 真机端侧质量基准自检卡片（离线跑 6 题代表用例并支持一键导出标准评测 JSON）。
class _LocalQualityBenchmarkCard extends ConsumerStatefulWidget {
  const _LocalQualityBenchmarkCard();

  @override
  ConsumerState<_LocalQualityBenchmarkCard> createState() =>
      _LocalQualityBenchmarkCardState();
}

class _LocalQualityBenchmarkCardState
    extends ConsumerState<_LocalQualityBenchmarkCard> {
  bool _isRunning = false;
  int _completed = 0;
  LocalBenchmarkReport? _report;
  String? _error;

  Future<void> _runBenchmark() async {
    final active = ref.read(settingsProvider).activeModel;
    if (active == null || active.status != ModelDownloadStatus.ready) {
      setState(() {
        _error = '请先下载上方任意一档离线 GGUF 模型后再运行端侧自检。';
      });
      return;
    }

    setState(() {
      _isRunning = true;
      _completed = 0;
      _error = null;
      _report = null;
    });

    try {
      final engine = LocalLlmChatEngine(
        bridge: ref.read(localLlmBridgeProvider),
        activeModelResolver: () => ref.read(settingsProvider).activeModel,
      );
      final runner = LocalQualityBenchmarkRunner(engine: engine);
      final report = await runner.run(
        runLabel: '${active.spec.id}-m5-iphone',
        onProgress: (done, _) {
          if (mounted) {
            setState(() => _completed = done);
          }
        },
      );
      if (mounted) {
        setState(() {
          _report = report;
          _isRunning = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '自检执行异常：$e';
          _isRunning = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final total = LocalQualityBenchmarkRunner.cases.length;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.speed_rounded, size: 18, color: colors.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '端侧质量基准自检（6 题离线实测）',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                FilledButton.tonal(
                  onPressed: _isRunning ? null : _runBenchmark,
                  child: Text(_isRunning ? '$_completed/$total' : '一键自检'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '在手机本地依次验证备忘 JSON 合规率、防误触发、RAG 忠实度、多轮上下文、零幻觉与生成速度，并可复制 JSON 供 Python LLM-as-a-Judge 深度评分。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            if (_isRunning) ...[
              const SizedBox(height: 10),
              LinearProgressIndicator(value: _completed / total),
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(color: colors.error),
              ),
            ],
            if (_report != null) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  Chip(
                    label: Text(
                      '通过 ${_report!.passCount}/$total',
                      style: const TextStyle(fontSize: 12),
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                  Chip(
                    label: Text(
                      'TTFT ${_report!.avgTtftMs.toStringAsFixed(0)} ms',
                      style: const TextStyle(fontSize: 12),
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                  Chip(
                    label: Text(
                      '${_report!.avgTokensPerSecond.toStringAsFixed(1)} tok/s',
                      style: const TextStyle(fontSize: 12),
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                  Chip(
                    label: Text(
                      '乱码 ${_report!.garbledCount} · 复读 ${_report!.degenerateCount}',
                      style: const TextStyle(fontSize: 12),
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: () {
                    Clipboard.setData(
                      ClipboardData(text: _report!.toExportJson()),
                    );
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('已复制端侧评测 JSON，可直接传给 eval.run_llm_eval 打分'),
                      ),
                    );
                  },
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  label: const Text('复制评测 JSON'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}


class _DemoScenarioCard extends ConsumerStatefulWidget {
  const _DemoScenarioCard();

  @override
  ConsumerState<_DemoScenarioCard> createState() => _DemoScenarioCardState();
}

class _DemoScenarioCardState extends ConsumerState<_DemoScenarioCard> {
  bool _working = false;
  String? _statusText;

  Future<void> _loadDemo() async {
    if (_working) return;
    setState(() {
      _working = true;
      _statusText = null;
    });
    try {
      final summary = await DemoScenarioSeeder.seed(
        ledgerRepository: ref.read(localLedgerRepositoryProvider),
        shotsRepository: ref.read(localShotsRepositoryProvider),
        memoryRepository: ref.read(memoryRepositoryProvider),
        notesRepository: ref.read(notesRepositoryProvider),
      );
      await ref.read(ledgerProvider.notifier).load();
      await ref.read(shotsProvider.notifier).load();
      await ref.read(memoryProvider.notifier).loadMemories();
      await ref.read(notesProvider.notifier).loadNotes();
      if (!mounted) return;
      setState(() {
        _statusText =
            '已加载演示剧本：${summary.ledgerEntriesAffected} 笔账单 · ${summary.shotsAffected} 条截忆 · ${summary.memoriesAffected} 条偏好 · ${summary.notesAffected} 条私密备忘';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusText = '加载演示剧本失败：$e');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _clearDemo() async {
    if (_working) return;
    setState(() {
      _working = true;
      _statusText = null;
    });
    try {
      final summary = await DemoScenarioSeeder.clear(
        ledgerRepository: ref.read(localLedgerRepositoryProvider),
        shotsRepository: ref.read(localShotsRepositoryProvider),
        memoryRepository: ref.read(memoryRepositoryProvider),
        notesRepository: ref.read(notesRepositoryProvider),
      );
      await ref.read(ledgerProvider.notifier).load();
      await ref.read(shotsProvider.notifier).load();
      await ref.read(memoryProvider.notifier).loadMemories();
      await ref.read(notesProvider.notifier).loadNotes();
      if (!mounted) return;
      setState(() {
        _statusText =
            '已清理演示数据：${summary.memoriesAffected} 条偏好 · ${summary.notesAffected} 条私密备忘及演示账单/截忆';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusText = '清理演示数据失败：$e');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '一键写入冲突日程、逾期待办与晚间健身偏好（带 [Demo] 标记），回到首页点击「AI 智能重排今日冲突与待办」即可 30 秒复现高光演示；演示完可一键彻底还原。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _working ? null : _loadDemo,
                    icon: const Icon(Icons.play_circle_outline_rounded, size: 18),
                    label: const Text('加载演示剧本'),
                  ),
                ),
                const SizedBox(width: 10),
                OutlinedButton.icon(
                  onPressed: _working ? null : _clearDemo,
                  icon: const Icon(Icons.cleaning_services_outlined, size: 17),
                  label: const Text('一键清理'),
                ),
              ],
            ),
            if (_statusText != null) ...[
              const SizedBox(height: 8),
              Text(
                _statusText!,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
