import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/user_memory.dart';
import '../services/offline_hybrid_rag.dart';
import '../storage/local_memory_store.dart';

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
      for (final c in candidates) {
        await repo.upsertMemory(c);
      }
      await loadMemories();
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
    await ref.read(memoryRepositoryProvider).upsertMemory(
      ExtractedMemory(
        category: category,
        factKey: 'manual_${DateTime.now().millisecondsSinceEpoch}',
        content: trimmed,
        isPrivate: isPrivate,
      ),
    );
    await loadMemories();
  }

  Future<void> updateMemory(int id, String newContent) async {
    final trimmed = newContent.trim();
    if (trimmed.isEmpty) return;
    await ref.read(memoryRepositoryProvider).updateMemoryContent(id, trimmed);
    await loadMemories();
  }

  Future<void> deleteMemory(int id) async {
    await ref.read(memoryRepositoryProvider).deleteMemory(id);
    await loadMemories();
  }
}

final memoryProvider = NotifierProvider<MemoryNotifier, MemoryState>(
  MemoryNotifier.new,
);
