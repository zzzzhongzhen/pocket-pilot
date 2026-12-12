import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/shot_memory.dart';
import '../services/local_llm_bridge.dart';
import '../services/ocr_repository.dart';
import '../services/shot_classifier_service.dart';
import '../storage/local_shots_store.dart';
import 'chat_provider.dart';
import 'settings_provider.dart';

class ShotsSyncResult {
  const ShotsSyncResult({
    required this.granted,
    required this.addedCount,
    required this.skippedCount,
    required this.receiptCandidates,
  });

  final bool granted;
  final int addedCount;
  final int skippedCount;
  final List<ShotMemory> receiptCandidates;
}

class ShotsState {
  const ShotsState({
    this.shots = const [],
    this.searchResults = const [],
    this.selectedCategory,
    this.searchQuery = '',
    this.isLoading = false,
    this.isSyncing = false,
    this.errorMessage,
  });

  final List<ShotMemory> shots;
  final List<ShotMemory> searchResults;
  final ShotCategory? selectedCategory;
  final String searchQuery;
  final bool isLoading;
  final bool isSyncing;
  final String? errorMessage;

  List<ShotMemory> get displayedShots {
    final base = searchQuery.trim().isNotEmpty ? searchResults : shots;
    if (selectedCategory == null) return base;
    return base.where((s) => s.category == selectedCategory).toList();
  }

  ShotsState copyWith({
    List<ShotMemory>? shots,
    List<ShotMemory>? searchResults,
    ShotCategory? selectedCategory,
    bool clearCategory = false,
    String? searchQuery,
    bool? isLoading,
    bool? isSyncing,
    String? errorMessage,
  }) {
    return ShotsState(
      shots: shots ?? this.shots,
      searchResults: searchResults ?? this.searchResults,
      selectedCategory: clearCategory
          ? null
          : (selectedCategory ?? this.selectedCategory),
      searchQuery: searchQuery ?? this.searchQuery,
      isLoading: isLoading ?? this.isLoading,
      isSyncing: isSyncing ?? this.isSyncing,
      errorMessage: errorMessage,
    );
  }
}

final localShotsRepositoryProvider = Provider<LocalShotsRepository>((ref) {
  return SqfliteLocalShotsStore();
});

final shotsProvider = StateNotifierProvider<ShotsNotifier, ShotsState>((ref) {
  return ShotsNotifier(
    repo: ref.watch(localShotsRepositoryProvider),
    ocrRepo: ref.watch(ocrRepositoryProvider),
    llmBridge: ref.watch(localLlmBridgeProvider),
  )..load();
});

class ShotsNotifier extends StateNotifier<ShotsState> {
  ShotsNotifier({
    required LocalShotsRepository repo,
    required OcrRepository ocrRepo,
    LocalLlmBridge? llmBridge,
    ShotClassifierService classifier = const ShotClassifierService(),
  }) : super(const ShotsState()) {
    _repo = repo;
    _ocrRepo = ocrRepo;
    _llmBridge = llmBridge;
    _classifier = classifier;
  }

  late final LocalShotsRepository _repo;
  late final OcrRepository _ocrRepo;
  late final LocalLlmBridge? _llmBridge;
  late final ShotClassifierService _classifier;

  Future<void> load() async {
    state = state.copyWith(isLoading: true, errorMessage: null);
    try {
      final all = await _repo.listShots();
      state = state.copyWith(shots: all, isLoading: false);
      if (state.searchQuery.trim().isNotEmpty) {
        await search(state.searchQuery);
      }
    } catch (err) {
      state = state.copyWith(isLoading: false, errorMessage: err.toString());
    }
  }

  void setCategory(ShotCategory? category) {
    if (category == null) {
      state = state.copyWith(clearCategory: true);
    } else {
      state = state.copyWith(selectedCategory: category);
    }
  }

  /// 一键同步 iOS 截屏相册（离线 Vision OCR + 去重 + BGE 向量回填 + 识别小票候选）。
  Future<ShotsSyncResult> syncRecentScreenshots({int limit = 15}) async {
    state = state.copyWith(isSyncing: true, errorMessage: null);
    try {
      final batch = await _ocrRepo.fetchRecentScreenshots(limit: limit);
      if (!batch.granted) {
        state = state.copyWith(isSyncing: false);
        return const ShotsSyncResult(
          granted: false,
          addedCount: 0,
          skippedCount: 0,
          receiptCandidates: [],
        );
      }

      var added = 0;
      var skipped = 0;
      final receipts = <ShotMemory>[];
      final existingList = await _repo.listShots();
      final byAssetId = <String, ShotMemory>{
        for (final s in existingList)
          if (s.assetId != null && s.assetId!.isNotEmpty) s.assetId!: s,
      };

      for (final raw in batch.items) {
        final existing = raw.assetId.isNotEmpty ? byAssetId[raw.assetId] : null;
        if (existing != null) {
          final reclas = _classifier.classify(raw.ocrText);
          final needThumbRefresh =
              raw.thumbnailPath.isNotEmpty &&
              existing.imagePath != raw.thumbnailPath;
          final needReclassify =
              existing.category == ShotCategory.other &&
              reclas.category != ShotCategory.other;
          if (needThumbRefresh || needReclassify) {
            await _repo.upsertShot(
              existing.copyWith(
                imagePath: raw.thumbnailPath.isNotEmpty
                    ? raw.thumbnailPath
                    : existing.imagePath,
                category: needReclassify ? reclas.category : existing.category,
                tags: needReclassify ? reclas.tags : existing.tags,
              ),
            );
          }
          skipped += 1;
          continue;
        }
        final saved = await ingestOcrText(
          ocrText: raw.ocrText,
          assetId: raw.assetId.isEmpty ? null : raw.assetId,
          imagePath: raw.thumbnailPath,
          capturedAt: raw.capturedAt,
          reloadAfter: false,
        );
        added += 1;
        if (saved.category == ShotCategory.receipt) {
          receipts.add(saved);
        }
      }

      await load();
      state = state.copyWith(isSyncing: false);
      return ShotsSyncResult(
        granted: true,
        addedCount: added,
        skippedCount: skipped,
        receiptCandidates: receipts,
      );
    } catch (err) {
      state = state.copyWith(isSyncing: false, errorMessage: err.toString());
      rethrow;
    }
  }

  Future<ShotMemory> ingestOcrText({
    required String ocrText,
    String? assetId,
    String imagePath = '',
    DateTime? capturedAt,
    bool isDemo = false,
    bool reloadAfter = true,
  }) async {
    final cls = _classifier.classify(ocrText);
    Float32List? vec;
    String? modelId;
    if (_llmBridge != null && ocrText.trim().isNotEmpty) {
      try {
        vec = await _llmBridge.embedText(ocrText);
        if (vec != null) modelId = 'bge-small-zh-v1.5';
      } catch (_) {
        vec = null;
      }
    }

    final saved = await _repo.upsertShot(
      ShotMemory(
        assetId: assetId,
        imagePath: imagePath,
        ocrText: ocrText,
        summary: cls.summary,
        category: cls.category,
        tags: cls.tags,
        capturedAt: capturedAt ?? DateTime.now(),
        embedding: vec,
        embeddingModel: modelId,
        isDemo: isDemo,
      ),
    );
    if (reloadAfter) {
      await load();
    }
    return saved;
  }

  Future<void> linkLedgerEntry(int shotId, int ledgerId) async {
    await _repo.linkLedgerEntry(shotId, ledgerId);
    await load();
  }

  Future<void> deleteShot(int id) async {
    await _repo.deleteShot(id);
    await load();
  }

  /// 512 维 BGE 语义 + 关键词混合本地秒搜（0 上传）。
  Future<void> search(String query) async {
    final q = query.trim();
    if (q.isEmpty) {
      state = state.copyWith(searchQuery: '', searchResults: const []);
      return;
    }
    Float32List? qVec;
    if (_llmBridge != null) {
      try {
        qVec = await _llmBridge.embedText(q);
      } catch (_) {
        qVec = null;
      }
    }

    final tokens = q
        .toLowerCase()
        .split(RegExp(r'[\s,，。！？]+'))
        .where((e) => e.isNotEmpty)
        .toList();

    final scored = <(ShotMemory, double)>[];
    for (final shot in state.shots) {
      final hay = '${shot.summary}\n${shot.ocrText}\n${shot.tags.join(' ')}'
          .toLowerCase();
      var kwScore = 0.0;
      if (hay.contains(q.toLowerCase())) {
        kwScore += 0.65;
      }
      if (tokens.isNotEmpty) {
        final hits = tokens.where(hay.contains).length;
        kwScore += 0.35 * (hits / tokens.length);
      }

      var vecScore = 0.0;
      if (qVec != null &&
          shot.embedding != null &&
          qVec.length == shot.embedding!.length) {
        vecScore = _cosineSimilarity(qVec, shot.embedding!).clamp(0.0, 1.0);
      }

      final combined = qVec != null && shot.embedding != null
          ? 0.65 * vecScore + 0.35 * kwScore
          : kwScore;

      if (combined >= 0.18) {
        scored.add((shot, combined));
      }
    }

    scored.sort((a, b) => b.$2.compareTo(a.$2));
    state = state.copyWith(
      searchQuery: query,
      searchResults: scored.map((e) => e.$1).toList(),
    );
  }

  static double _cosineSimilarity(Float32List a, Float32List b) {
    var dot = 0.0;
    var normA = 0.0;
    var normB = 0.0;
    for (var i = 0; i < a.length; i++) {
      dot += a[i] * b[i];
      normA += a[i] * a[i];
      normB += b[i] * b[i];
    }
    if (normA <= 0 || normB <= 0) return 0.0;
    return dot / (math.sqrt(normA) * math.sqrt(normB));
  }
}
