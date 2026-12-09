import '../services/hybrid_router.dart';

/// M8a · 单轮对话的端云智能路由与隐私拦截审计快照。
/// 用于气泡顶部实时分流徽章，以及点击展开的「端云路由透视镜」Bottom Sheet。
class RoutingAuditRecord {
  const RoutingAuditRecord({
    required this.target,
    required this.ruleLayer,
    required this.reason,
    required this.latencyUs,
    this.complexityScore = 0.0,
    this.privacyLocked = false,
    this.blockedPrivateNotesCount = 0,
    this.blockedPrivateMemoriesCount = 0,
    this.uploadedMemorySnippets = const [],
    this.ragBackend = '本地词法哈希',
  });

  final RouteTarget target;
  final String ruleLayer;
  final String reason;
  final int latencyUs;
  final double complexityScore;
  final bool privacyLocked;

  /// 走云端时被端侧物理拦截、绝不外发的本地私密备忘条数。
  final int blockedPrivateNotesCount;

  /// 走云端时被端侧物理拦截、绝不外发的私密记忆条数。
  final int blockedPrivateMemoriesCount;

  /// 走云端时实际外发的非敏感长期偏好摘要（走端侧时恒为空列表）。
  final List<String> uploadedMemorySnippets;

  /// 本次本地检索使用的向量后端描述。
  final String ragBackend;

  bool get isLocal => target == RouteTarget.local;

  int get totalBlockedPrivateCount =>
      blockedPrivateNotesCount + blockedPrivateMemoriesCount;

  String get formattedLatency {
    if (latencyUs < 1000) return '$latencyUsµs';
    return '${(latencyUs / 1000).toStringAsFixed(2)}ms';
  }

  String get ruleLayerLabel => switch (ruleLayer) {
    'L1-privacy' => 'L1 隐私红线闸门',
    'L1-offline' => 'L1 离线容灾闸门',
    'L1-realtime' => 'L1 实时工具闸门',
    'L2-complexity' => 'L2 复杂度规划分流',
    'L2-fallback' => 'L2 端侧未就绪降级',
    'L2-simple' => 'L2 轻量端侧秒答',
    'force-local' => '手动锁定纯本地隐私模式',
    _ => ruleLayer,
  };
}
