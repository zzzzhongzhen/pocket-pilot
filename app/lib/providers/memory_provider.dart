import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/local_model_info.dart';
import '../models/user_memory.dart';
import '../services/offline_hybrid_rag.dart';
import '../storage/local_memory_store.dart';
import 'settings_provider.dart';

final memoryRepositoryProvider = Provider<LocalMemoryRepository>(
  (ref) => SqfliteLocalMemoryStore(),
);

final offlineRagServiceProvider = Provider<OfflineHybridRagService>(
  (ref) => OfflineHybridRagService(),
);

class MemoryState {
  const MemoryState({
    this.memories = const [],
    this.searchQuery = '',
    this.isLoading = false,
  });

  final List<UserMemory> memories;
  final String searchQuery;
  final bool isLoading;

  MemoryState copyWith({
    List<UserMemory>? memories,
    String? searchQuery,
    bool? isLoading,
  }) {
    return MemoryState(
      memories: memories ?? this.memories,
      searchQuery: searchQuery ?? this.searchQuery,
      isLoading: isLoading ?? this.isLoading,
    );
  }
}

class MemoryNotifier extends Notifier<MemoryState> {
  int _loadSeq = 0;

  @override
  MemoryState build() {
    Future<void>.microtask(loadMemories);
    return const MemoryState(isLoading: true);
  }

  Future<void> loadMemories({String? query}) async {
    final nextQuery = query ?? state.searchQuery;
    final seq = ++_loadSeq;
    state = state.copyWith(searchQuery: nextQuery, isLoading: true);
    try {
      final list = await ref
          .read(memoryRepositoryProvider)
          .listMemories(query: nextQuery);
      if (seq != _loadSeq) return; // 丢弃过期慢查询结果
      state = state.copyWith(memories: list, isLoading: false);
    } catch (_) {
      if (seq != _loadSeq) return;
      state = state.copyWith(isLoading: false);
    }
  }

  /// 从日常对话中自动抽取长期记忆并按 `(category, factKey)` 冲突覆盖更新。
  Future<int> extractAndSaveFromMessage(
    String text, {
    bool forcePrivate = false,
  }) async {
    final candidates = MemoryExtractor.extract(text, forcePrivate: forcePrivate);
    if (candidates.isEmpty) return 0;
    try {
      final repo = ref.read(memoryRepositoryProvider);
      final toEmbed = <UserMemory>[];
      for (final c in candidates) {
        final saved = await repo.upsertMemory(c);
        if (saved.embedding == null) {
          toEmbed.add(saved);
        }
      }
      await loadMemories();
      for (final m in toEmbed) {
        _scheduleMemoryEmbedding(m, repo);
      }
      return candidates.length;
    } catch (_) {
      return 0;
    }
  }

  Future<void> addManualMemory({
    required MemoryCategory category,
    required String content,
    bool isPrivate = false,
  }) async {
    final trimmed = content.trim();
    if (trimmed.isEmpty) return;
    final repo = ref.read(memoryRepositoryProvider);
    final saved = await repo.upsertMemory(
      ExtractedMemory(
        category: category,
        factKey: 'manual_${DateTime.now().millisecondsSinceEpoch}',
        content: trimmed,
        isPrivate: isPrivate,
      ),
    );
    await loadMemories();
    _scheduleMemoryEmbedding(saved, repo);
  }

  Future<void> updateMemory(int id, String newContent) async {
    final trimmed = newContent.trim();
    if (trimmed.isEmpty) return;
    final repo = ref.read(memoryRepositoryProvider);
    await repo.updateMemoryContent(id, trimmed);
    await loadMemories();
    final updated = state.memories.where((m) => m.id == id).firstOrNull;
    if (updated != null) {
      _scheduleMemoryEmbedding(updated, repo);
    }
  }

  void _scheduleMemoryEmbedding(UserMemory memory, LocalMemoryRepository repo) {
    final embModel = ref.read(settingsProvider).embeddingModel;
    if (embModel == null ||
        embModel.status != ModelDownloadStatus.ready ||
        embModel.localPath == null) {
      return;
    }
    final bridge = ref.read(localLlmBridgeProvider);
    final indexText = RagDocument.fromMemory(memory).indexableText;
    unawaited(() async {
      try {
        await bridge.loadEmbeddingModel(
          modelPath: embModel.localPath!,
          nCtx: embModel.spec.nCtx,
        );
        final vec = await bridge.embedText(indexText);
        if (vec != null && vec.isNotEmpty) {
          await repo.updateEmbedding(memory.id, vec, embModel.spec.id);
        }
      } catch (_) {
        // 写入期向量预计算失败静默忽略，检索时会自动懒补算或降级
      }
    }());
  }

  Future<void> deleteMemory(int id) async {
    await ref.read(memoryRepositoryProvider).deleteMemory(id);
    await loadMemories();
  }
}

final memoryProvider = NotifierProvider<MemoryNotifier, MemoryState>(
  MemoryNotifier.new,
);
