import 'dart:math' as math;
import 'dart:typed_data';

import '../models/private_note.dart';
import '../models/user_memory.dart';

/// 参与端侧离线 RAG 检索的统一文档结构（兼容私人备忘与长期记忆，携带可选向量缓存）。
class RagDocument {
  const RagDocument({
    required this.id,
    required this.content,
    required this.sourceType,
    required this.isPrivate,
    this.tags = const [],
    this.recordId,
    this.embedding,
    this.embeddingModel,
  });

  final String id;
  final String content;
  final String sourceType; // 'note' | 'memory'
  final bool isPrivate;
  final List<String> tags;
  final int? recordId;
  final Float32List? embedding;
  final String? embeddingModel;

  /// 写入时缓存与检索时补算共用的标准索引文本，确保向量语义空间一致。
  String get indexableText =>
      tags.isEmpty ? content : '$content ${tags.join(' ')}';

  factory RagDocument.fromNote(PrivateNote note) => RagDocument(
    id: 'note_${note.id}',
    recordId: note.id,
    content: note.content,
    sourceType: 'note',
    isPrivate: true,
    tags: note.tags,
    embedding: note.embedding,
    embeddingModel: note.embeddingModel,
  );

  factory RagDocument.fromMemory(UserMemory memory) => RagDocument(
    id: 'mem_${memory.id}',
    recordId: memory.id,
    content: memory.content,
    sourceType: 'memory',
    isPrivate: memory.isPrivate,
    tags: [memory.categoryLabel],
    embedding: memory.embedding,
    embeddingModel: memory.embeddingModel,
  );
}

class RagHit {
  const RagHit({
    required this.document,
    required this.rrfScore,
    required this.bm25Score,
    required this.vectorScore,
  });

  final RagDocument document;
  final double rrfScore;
  final double bm25Score;
  final double vectorScore;
}

/// 端侧文本向量化抽象接口：
/// - M3 默认使用轻量零内存开销的 [CharNgramHashEmbedder]（256 维归一化特征向量 + 同义词簇扩展）；
/// - 后续可无缝替换为 `llama.cpp` 端侧 Embedding 模型输出向量，检索与 RRF 重排代码零改动。
abstract interface class TextEmbedder {
  List<double> embed(String text);
}

class CharNgramHashEmbedder implements TextEmbedder {
  const CharNgramHashEmbedder({this.dimensions = 256});

  final int dimensions;

  /// 个人生活/日程管家领域同义词簇：让轻量端侧向量具备跨近义词语义召回能力。
  static const List<List<String>> _synonymClusters = [
    ['社保卡', '医保卡', '社保', '医保', '看病', '就医', '医院', '挂号', '医疗'],
    ['牙科', '看牙', '补牙', '拔牙', '口腔', '牙齿', '牙医', '复查'],
    ['护照', '身份证', '证件', '签证', '出国', '出差', '登机'],
    ['密码', 'wifi', '宽带', '网络', '路由器', '连网', '上网', '门禁', '门锁', '钥匙'],
    ['海鲜', '忌口', '过敏', '虾', '蟹', '贝类', '饮食', '吃饭', '聚餐', '餐厅'],
    ['咖啡', '手冲', '拿铁', '美式', '饮品', '咖啡馆', '喝什么'],
    ['健身', '锻炼', '运动', '跑步', '撸铁', '健身房', '瑜伽'],
    ['住址', '住在', '地址', '南山', '福田', '小区', '回家', '附近'],
    ['体检', '报告', '化验', '抽血', '血压', '健康'],
    ['车位', '停车', '车牌', '地库', 'b2', '开车'],
  ];

  static final RegExp _noisePattern = RegExp(
    r'[\s，。！？、；：“”‘’（）()\[\]{}<>,.?!:;\-_/\\]+',
  );

  @override
  List<double> embed(String text) {
    final vec = List<double>.filled(dimensions, 0.0);
    final normalized = text.toLowerCase().replaceAll(_noisePattern, '');
    if (normalized.isEmpty) return vec;

    void addFeature(String feature, double weight) {
      final hash = _fnv1a(feature);
      final bucket = hash % dimensions;
      final sign = ((hash >> 8) & 1) == 0 ? 1.0 : -1.0;
      vec[bucket] += sign * weight;
    }

    // 1. 中文/字符 1-gram 与 2-gram（2-gram 权重更高，捕捉词组语义）
    for (var i = 0; i < normalized.length; i++) {
      addFeature('u:${normalized[i]}', 0.6);
      if (i + 1 < normalized.length) {
        addFeature('b:${normalized.substring(i, i + 2)}', 1.4);
      }
    }

    // 2. 领域同义词簇扩展（把“看病”与“社保卡/医保卡”投射到同一语义概念维度）
    for (var clusterIdx = 0; clusterIdx < _synonymClusters.length; clusterIdx++) {
      final cluster = _synonymClusters[clusterIdx];
      var hitCount = 0;
      for (final term in cluster) {
        if (normalized.contains(term)) {
          hitCount += 1;
        }
      }
      if (hitCount > 0) {
        addFeature('concept:$clusterIdx', 2.4 + math.min(hitCount, 3) * 0.4);
      }
    }

    // L2 归一化，便于直接做点积求余弦相似度
    var normSq = 0.0;
    for (final v in vec) {
      normSq += v * v;
    }
    if (normSq <= 0) return vec;
    final norm = math.sqrt(normSq);
    for (var i = 0; i < dimensions; i++) {
      vec[i] /= norm;
    }
    return vec;
  }

  static int _fnv1a(String input) {
    var hash = 0x811c9dc5;
    for (final unit in input.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash;
  }
}

/// M3 · 端侧离线混合 RAG 检索引擎（BM25 词法 + 本地向量余弦 + RRF 融合重排）。
class OfflineHybridRagService {
  OfflineHybridRagService({
    TextEmbedder? embedder,
    this.rrfK = 60,
  }) : _embedder = embedder ?? const CharNgramHashEmbedder();

  final TextEmbedder _embedder;
  final int rrfK;

  /// 同步离线混合检索（BM25 + 轻量 N-gram 特征哈希向量 + RRF 融合重排）。
  /// [includePrivate] 为 false 时强制过滤掉所有私密备忘与敏感记忆（供云端推理调用，保证隐私零泄漏）。
  List<RagHit> search({
    required String query,
    required List<RagDocument> corpus,
    int topK = 3,
    bool includePrivate = true,
  }) {
    final trimmed = query.trim();
    if (trimmed.isEmpty || corpus.isEmpty || topK <= 0) {
      return const [];
    }

    final candidates = includePrivate
        ? corpus
        : corpus.where((d) => !d.isPrivate).toList();
    if (candidates.isEmpty) return const [];

    final bm25Scores = _computeBm25Scores(trimmed, candidates);
    final qVec = _embedder.embed(trimmed);
    final vecScores = <int, double>{};
    for (var i = 0; i < candidates.length; i++) {
      final dVec = _embedder.embed(candidates[i].indexableText);
      vecScores[i] = _dot(qVec, dVec);
    }

    return _fuseRrf(
      candidates: candidates,
      bm25Scores: bm25Scores,
      vecScores: vecScores,
      vecThreshold: 0.14,
      topK: topK,
    );
  }

  /// M3.5 异步离线混合检索：
  /// - 当端侧真实 Embedding 模型（如 `bge-small-zh-v1.5`）就绪时，优先使用神经网络句向量；
  /// - 已命中 SQLite `BLOB` 缓存且模型版本一致的文档零推理直接复用；缺失或旧版本文档懒补算并通过 [onCacheBackfill] 回写；
  /// - 若模型未下载、查询向量为空或原生推理异常，自动无感降级回同步 [CharNgramHashEmbedder] 检索。
  Future<List<RagHit>> searchAsync({
    required String query,
    required List<RagDocument> corpus,
    int topK = 3,
    bool includePrivate = true,
    String? neuralModelId,
    Future<Float32List?> Function(String text)? neuralEmbedder,
    Future<void> Function(RagDocument doc, Float32List vector)? onCacheBackfill,
    double neuralVecThreshold = 0.45,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || corpus.isEmpty || topK <= 0) {
      return const [];
    }

    if (neuralModelId == null || neuralEmbedder == null) {
      return search(
        query: trimmed,
        corpus: corpus,
        topK: topK,
        includePrivate: includePrivate,
      );
    }

    final candidates = includePrivate
        ? corpus
        : corpus.where((d) => !d.isPrivate).toList();
    if (candidates.isEmpty) return const [];

    Float32List? qVec;
    try {
      qVec = await neuralEmbedder(trimmed);
    } catch (_) {
      qVec = null;
    }

    if (qVec == null || qVec.isEmpty) {
      return search(
        query: trimmed,
        corpus: candidates,
        topK: topK,
        includePrivate: includePrivate,
      );
    }

    final bm25Scores = _computeBm25Scores(trimmed, candidates);
    final vecScores = <int, double>{};
    for (var i = 0; i < candidates.length; i++) {
      final doc = candidates[i];
      Float32List? dVec;
      final cached = doc.embedding;
      if (cached != null &&
          doc.embeddingModel == neuralModelId &&
          cached.length == qVec.length) {
        dVec = cached;
      } else {
        try {
          final computed = await neuralEmbedder(doc.indexableText);
          if (computed != null && computed.length == qVec.length) {
            dVec = computed;
            if (onCacheBackfill != null) {
              try {
                await onCacheBackfill(doc, computed);
              } catch (_) {
                // 回写失败不阻断本次检索
              }
            }
          }
        } catch (_) {
          dVec = null;
        }
      }
      vecScores[i] = dVec == null ? 0.0 : _cosineF32(qVec, dVec);
    }

    return _fuseRrf(
      candidates: candidates,
      bm25Scores: bm25Scores,
      vecScores: vecScores,
      vecThreshold: neuralVecThreshold,
      topK: topK,
    );
  }

  Map<int, double> _computeBm25Scores(String query, List<RagDocument> candidates) {
    final queryTokens = _tokenize(query);
    final docTokensList = candidates
        .map((d) => _tokenize(d.indexableText))
        .toList();
    final avgDocLen =
        docTokensList.fold<int>(0, (sum, t) => sum + t.length) /
        math.max(1, docTokensList.length);

    final df = <String, int>{};
    for (final tokens in docTokensList) {
      for (final tok in tokens.toSet()) {
        df[tok] = (df[tok] ?? 0) + 1;
      }
    }

    final bm25Scores = <int, double>{};
    const k1 = 1.5;
    const b = 0.75;
    final totalDocs = candidates.length;

    for (var i = 0; i < totalDocs; i++) {
      final docTokens = docTokensList[i];
      if (docTokens.isEmpty) {
        bm25Scores[i] = 0.0;
        continue;
      }
      final tfMap = <String, int>{};
      for (final t in docTokens) {
        tfMap[t] = (tfMap[t] ?? 0) + 1;
      }
      var score = 0.0;
      for (final qTok in queryTokens) {
        final tf = tfMap[qTok] ?? 0;
        if (tf == 0) continue;
        final docFreq = df[qTok] ?? 0;
        final idf = math.log(1 + (totalDocs - docFreq + 0.5) / (docFreq + 0.5));
        final denom = tf + k1 * (1 - b + b * (docTokens.length / avgDocLen));
        score += idf * ((tf * (k1 + 1)) / denom);
      }
      bm25Scores[i] = score;
    }
    return bm25Scores;
  }

  List<RagHit> _fuseRrf({
    required List<RagDocument> candidates,
    required Map<int, double> bm25Scores,
    required Map<int, double> vecScores,
    required double vecThreshold,
    required int topK,
  }) {
    final totalDocs = candidates.length;
    final bm25Ranked = List<int>.generate(totalDocs, (i) => i)
      ..sort((a, b) => bm25Scores[b]!.compareTo(bm25Scores[a]!));
    final vecRanked = List<int>.generate(totalDocs, (i) => i)
      ..sort((a, b) => vecScores[b]!.compareTo(vecScores[a]!));

    final bm25RankMap = <int, int>{};
    for (var rank = 0; rank < bm25Ranked.length; rank++) {
      bm25RankMap[bm25Ranked[rank]] = rank + 1;
    }
    final vecRankMap = <int, int>{};
    for (var rank = 0; rank < vecRanked.length; rank++) {
      vecRankMap[vecRanked[rank]] = rank + 1;
    }

    final hits = <RagHit>[];
    for (var i = 0; i < totalDocs; i++) {
      final bm25 = bm25Scores[i]!;
      final vec = vecScores[i]!;
      // 过滤单字停用词偶然命中的弱噪音，避免向云端塞入无关记忆
      if (bm25 < 0.45 && vec < vecThreshold) {
        continue;
      }
      var rrf = 0.0;
      if (bm25 >= 0.45) {
        rrf += 1.0 / (rrfK + bm25RankMap[i]!);
      }
      if (vec >= vecThreshold) {
        rrf += 1.0 / (rrfK + vecRankMap[i]!);
      }
      hits.add(
        RagHit(
          document: candidates[i],
          rrfScore: rrf,
          bm25Score: bm25,
          vectorScore: vec,
        ),
      );
    }

    hits.sort((a, b) {
      final rrfCmp = b.rrfScore.compareTo(a.rrfScore);
      if (rrfCmp != 0) return rrfCmp;
      return (b.bm25Score + b.vectorScore).compareTo(a.bm25Score + a.vectorScore);
    });

    return hits.take(topK).toList();
  }

  static const Set<String> _stopChars = {
    '我', '你', '他', '她', '它', '的', '了', '在', '是', '有',
    '吗', '呢', '吧', '啊', '去', '想', '帮', '请', '把', '给',
    '和', '与', '要', '这', '那', '个', '一', '下', '上', '什', '么',
  };

  static List<String> _tokenize(String text) {
    final cleaned = text
        .toLowerCase()
        .replaceAll(RegExp(r'[\s，。！？、；：“”‘’（）()\[\]{}<>,.?!:;\-_/\\]+'), '');
    if (cleaned.isEmpty) return const [];
    final tokens = <String>[];
    for (var i = 0; i < cleaned.length; i++) {
      final ch = cleaned[i];
      if (!_stopChars.contains(ch)) {
        tokens.add(ch);
      }
      if (i + 1 < cleaned.length) {
        tokens.add(cleaned.substring(i, i + 2));
      }
    }
    return tokens;
  }

  static double _dot(List<double> a, List<double> b) {
    var sum = 0.0;
    final len = math.min(a.length, b.length);
    for (var i = 0; i < len; i++) {
      sum += a[i] * b[i];
    }
    return sum;
  }

  static double _cosineF32(Float32List a, Float32List b) {
    if (a.length != b.length || a.isEmpty) return 0.0;
    var dot = 0.0;
    var normA = 0.0;
    var normB = 0.0;
    for (var i = 0; i < a.length; i++) {
      final av = a[i];
      final bv = b[i];
      dot += av * bv;
      normA += av * av;
      normB += bv * bv;
    }
    if (normA <= 0.0 || normB <= 0.0) return 0.0;
    return dot / (math.sqrt(normA) * math.sqrt(normB));
  }
}
