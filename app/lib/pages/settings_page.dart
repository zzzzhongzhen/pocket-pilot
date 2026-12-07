import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../config/app_config.dart';
import '../models/calendar_event.dart';
import '../models/local_model_info.dart';
import '../providers/calendar_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/speech_provider.dart';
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
        ],
      ),
    );
  }
}

class _PermissionsCard extends ConsumerWidget {
  const _PermissionsCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final calState = ref.watch(calendarProvider);
    final notifier = ref.read(calendarProvider.notifier);
    final status = calState.permissionStatus;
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
