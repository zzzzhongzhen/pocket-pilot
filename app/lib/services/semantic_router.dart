import 'dart:math' as math;
import 'dart:typed_data';

import 'hybrid_router.dart';

class SemanticRouteOutcome {
  const SemanticRouteOutcome({
    required this.target,
    required this.cloudSimilarity,
    required this.localSimilarity,
    required this.margin,
    required this.latencyUs,
  });

  final RouteTarget target;
  final double cloudSimilarity;
  final double localSimilarity;
  final double margin;
  final int latencyUs;
}

/// M9e · 基于本地 BGE 向量的 L2 语义路由器（弥补正则关键词对口语隐含规划的漏判）。
class SemanticRouter {
  SemanticRouter();

  static const List<String> cloudPrototypes = [
    '手头有点紧，下周想去杭州逛两天',
    '帮我合理安排一趟周末旅行和开销',
    '这笔大额消费到底划不划算，给点意见',
    '结合我最近花销给点省钱和资金建议',
    '做一份详细的出行安排与时间规划',
    '对比一下这两个方案的优缺点再做决定',
  ];

  static const List<String> localPrototypes = [
    '记一下我的快递取件码和门禁密码',
    '帮我记下这件事存到本地备忘',
    '查一下我之前存的私密备忘记录',
    '你好，早上好，谢谢你的帮忙',
    '帮我找一下上次保存的那张截图',
  ];

  String? _cachedModelId;
  List<Float32List>? _cloudVectors;
  List<Float32List>? _localVectors;

  Future<void> _ensurePrototypes({
    required String modelId,
    required Future<Float32List?> Function(String text) embedder,
  }) async {
    if (_cachedModelId == modelId &&
        _cloudVectors != null &&
        _localVectors != null) {
      return;
    }
    final cloudVecs = <Float32List>[];
    for (final p in cloudPrototypes) {
      final v = await embedder(p);
      if (v != null && v.isNotEmpty) cloudVecs.add(v);
    }
    final localVecs = <Float32List>[];
    for (final p in localPrototypes) {
      final v = await embedder(p);
      if (v != null && v.isNotEmpty) localVecs.add(v);
    }
    if (cloudVecs.isNotEmpty && localVecs.isNotEmpty) {
      _cachedModelId = modelId;
      _cloudVectors = cloudVecs;
      _localVectors = localVecs;
    }
  }

  /// 计算输入文本与「云端复杂规划」和「端侧简单指令」原型的余弦相似度。
  Future<SemanticRouteOutcome?> classify({
    required String query,
    required String modelId,
    required Future<Float32List?> Function(String text) embedder,
    Float32List? precomputedQueryVec,
  }) async {
    final sw = Stopwatch()..start();
    await _ensurePrototypes(modelId: modelId, embedder: embedder);
    final cloudVecs = _cloudVectors;
    final localVecs = _localVectors;
    if (cloudVecs == null || localVecs == null) return null;

    final qVec = precomputedQueryVec ?? await embedder(query);
    if (qVec == null || qVec.isEmpty) return null;

    var maxCloud = -1.0;
    for (final v in cloudVecs) {
      final sim = _cosineSimilarity(qVec, v);
      if (sim > maxCloud) maxCloud = sim;
    }

    var maxLocal = -1.0;
    for (final v in localVecs) {
      final sim = _cosineSimilarity(qVec, v);
      if (sim > maxLocal) maxLocal = sim;
    }

    final margin = maxCloud - maxLocal;
    final target = (maxCloud >= 0.52 && margin >= 0.03)
        ? RouteTarget.cloud
        : RouteTarget.local;
    sw.stop();

    return SemanticRouteOutcome(
      target: target,
      cloudSimilarity: maxCloud,
      localSimilarity: maxLocal,
      margin: margin,
      latencyUs: sw.elapsedMicroseconds,
    );
  }

  static double _cosineSimilarity(Float32List a, Float32List b) {
    final len = math.min(a.length, b.length);
    if (len == 0) return 0.0;
    var dot = 0.0;
    var normA = 0.0;
    var normB = 0.0;
    for (var i = 0; i < len; i++) {
      final av = a[i];
      final bv = b[i];
      dot += av * bv;
      normA += av * av;
      normB += bv * bv;
    }
    final denom = math.sqrt(normA) * math.sqrt(normB);
    if (denom <= 1e-9) return 0.0;
    return dot / denom;
  }
}
