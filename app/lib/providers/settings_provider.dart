import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/local_model_info.dart';
import '../services/local_llm_bridge.dart';
import '../services/model_download_service.dart';

final localLlmBridgeProvider = Provider<LocalLlmBridge>(
  (ref) => MethodChannelLocalLlmBridge(),
);

final modelDownloadServiceProvider = Provider<ModelDownloadService>(
  (ref) => ModelDownloadService(),
);

class SettingsState {
  const SettingsState({
    this.inferenceMode = InferenceMode.cloudFirst,
    this.selectedModelId = 'qwen2.5-1.5b-q4',
    required this.models,
  });

  final InferenceMode inferenceMode;
  final String selectedModelId;
  final Map<String, LocalModelRecord> models;

  LocalModelRecord? get activeModel => models[selectedModelId];

  LocalModelRecord? get embeddingModel => models[LocalModelCatalog.bgeSmallZhQ8.id];

  int get totalDownloadedBytes {
    var total = 0;
    for (final rec in models.values) {
      if (rec.status == ModelDownloadStatus.ready) {
        total += rec.totalBytes > 0 ? rec.totalBytes : rec.downloadedBytes;
      }
    }
    return total;
  }

  SettingsState copyWith({
    InferenceMode? inferenceMode,
    String? selectedModelId,
    Map<String, LocalModelRecord>? models,
  }) {
    return SettingsState(
      inferenceMode: inferenceMode ?? this.inferenceMode,
      selectedModelId: selectedModelId ?? this.selectedModelId,
      models: models ?? this.models,
    );
  }
}

class SettingsNotifier extends Notifier<SettingsState> {
  static const _kInferenceModeKey = 'pp_inference_mode';
  static const _kSelectedModelKey = 'pp_selected_model_id';

  @override
  SettingsState build() {
    final initialModels = {
      for (final spec in LocalModelCatalog.all)
        spec.id: LocalModelRecord(spec: spec),
    };
    Future<void>.microtask(_hydrate);
    return SettingsState(models: initialModels);
  }

  Future<void> _hydrate() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedMode = prefs.getString(_kInferenceModeKey);
      final savedModelId = prefs.getString(_kSelectedModelKey);

      final mode = switch (savedMode) {
        'localOnly' => InferenceMode.localOnly,
        'auto' => InferenceMode.auto,
        _ => InferenceMode.cloudFirst,
      };
      final savedRecord = savedModelId != null ? state.models[savedModelId] : null;
      final selectedId =
          (savedRecord != null && savedRecord.spec.kind == LocalModelKind.chat)
          ? savedModelId!
          : state.selectedModelId;

      state = state.copyWith(inferenceMode: mode, selectedModelId: selectedId);
    } catch (_) {
      // 单元测试或平台插件未初始化时保持默认状态
    }

    await refreshLocalModels();
  }

  /// 扫描本地沙盒目录，刷新每个 GGUF 模型的就绪状态与磁盘占用。
  Future<void> refreshLocalModels() async {
    final downloader = ref.read(modelDownloadServiceProvider);
    final updated = Map<String, LocalModelRecord>.from(state.models);

    for (final spec in LocalModelCatalog.all) {
      final current = updated[spec.id]!;
      if (current.status == ModelDownloadStatus.downloading) continue;
      try {
        final info = await downloader.inspectLocalModel(spec);
        if (info != null) {
          updated[spec.id] = current.copyWith(
            status: ModelDownloadStatus.ready,
            downloadedBytes: info.sizeBytes,
            totalBytes: info.sizeBytes,
            localPath: info.path,
            clearError: true,
          );
        } else {
          final partialBytes = await downloader.inspectPartialBytes(spec);
          updated[spec.id] = current.copyWith(
            status: ModelDownloadStatus.notDownloaded,
            downloadedBytes: partialBytes,
            totalBytes: partialBytes > 0 ? spec.estimatedBytes : 0,
            clearLocalPath: true,
          );
        }
      } catch (_) {
        // 测试环境无 path_provider 实现时静默忽略
      }
    }

    state = state.copyWith(models: updated);
  }

  Future<void> setInferenceMode(InferenceMode mode) async {
    state = state.copyWith(inferenceMode: mode);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kInferenceModeKey, mode.name);
    } catch (_) {}
  }

  Future<void> selectModel(String modelId) async {
    final record = state.models[modelId];
    if (record == null || record.spec.kind != LocalModelKind.chat) return;
    state = state.copyWith(selectedModelId: modelId);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kSelectedModelKey, modelId);
    } catch (_) {}
  }

  Future<void> downloadModel(String modelId) async {
    final record = state.models[modelId];
    if (record == null || record.status == ModelDownloadStatus.downloading) {
      return;
    }

    _updateRecord(
      modelId,
      (r) => r.copyWith(
        status: ModelDownloadStatus.downloading,
        totalBytes: r.totalBytes > 0 ? r.totalBytes : r.spec.estimatedBytes,
        clearError: true,
      ),
    );

    final downloader = ref.read(modelDownloadServiceProvider);
    try {
      final path = await downloader.downloadModel(
        record.spec,
        onProgress: (received, total) {
          _updateRecord(
            modelId,
            (r) => r.copyWith(
              status: ModelDownloadStatus.downloading,
              downloadedBytes: received,
              totalBytes: total,
            ),
          );
        },
      );
      final info = await downloader.inspectLocalModel(record.spec);
      final finalSize = info?.sizeBytes ?? record.spec.estimatedBytes;
      _updateRecord(
        modelId,
        (r) => r.copyWith(
          status: ModelDownloadStatus.ready,
          downloadedBytes: finalSize,
          totalBytes: finalSize,
          localPath: path,
          clearError: true,
        ),
      );
    } catch (e) {
      final latest = state.models[modelId];
      // 若是用户主动取消，状态已被重置为 notDownloaded，不覆盖成 error
      if (latest?.status == ModelDownloadStatus.notDownloaded) return;
      _updateRecord(
        modelId,
        (r) => r.copyWith(
          status: ModelDownloadStatus.error,
          errorMessage: '下载失败：$e',
        ),
      );
    }
  }

  Future<void> cancelDownload(String modelId) async {
    final spec = state.models[modelId]?.spec;
    await ref.read(modelDownloadServiceProvider).cancelDownload(modelId, spec: spec);
    _updateRecord(
      modelId,
      (r) => r.copyWith(
        status: ModelDownloadStatus.notDownloaded,
        downloadedBytes: 0,
        totalBytes: 0,
        clearError: true,
      ),
    );
  }

  Future<void> deleteModel(String modelId) async {
    final record = state.models[modelId];
    if (record == null) return;
    // 删除前先通知原生层卸载对应模型句柄（Chat vs Embedding 独立释放）
    try {
      final bridge = ref.read(localLlmBridgeProvider);
      if (record.spec.kind == LocalModelKind.embedding) {
        await bridge.unloadEmbeddingModel();
      } else {
        await bridge.unloadModel();
      }
    } catch (_) {}
    await ref.read(modelDownloadServiceProvider).deleteModel(record.spec);
    _updateRecord(
      modelId,
      (r) => r.copyWith(
        status: ModelDownloadStatus.notDownloaded,
        downloadedBytes: 0,
        totalBytes: 0,
        clearLocalPath: true,
        clearError: true,
      ),
    );
  }

  void _updateRecord(
    String modelId,
    LocalModelRecord Function(LocalModelRecord) transform,
  ) {
    final current = state.models[modelId];
    if (current == null) return;
    final updated = Map<String, LocalModelRecord>.from(state.models);
    updated[modelId] = transform(current);
    state = state.copyWith(models: updated);
  }
}

final settingsProvider = NotifierProvider<SettingsNotifier, SettingsState>(
  SettingsNotifier.new,
);
