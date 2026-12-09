import 'package:material_ui/material_ui.dart';

import '../models/chat_message.dart';
import '../models/routing_audit.dart';

/// M8a · 气泡顶部鲜明的端云智能分流状态胶囊（点击弹出「端云路由透视镜」）。
class RoutingBadgeChip extends StatelessWidget {
  const RoutingBadgeChip({
    super.key,
    required this.audit,
    this.tokensPerSecond,
    required this.onTap,
  });

  final RoutingAuditRecord audit;
  final double? tokensPerSecond;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isLocal = audit.isLocal;

    final accentColor = isLocal ? const Color(0xFF0F766E) : cs.primary;
    final bgColor = isLocal
        ? const Color(0xFFECFDF5)
        : cs.primaryContainer.withValues(alpha: 0.45);
    final darkBgColor = accentColor.withValues(alpha: 0.18);

    final label = isLocal
        ? '端侧本地 · 0 上传'
        : (audit.totalBlockedPrivateCount > 0
              ? '云端协同 · 已拦截 ${audit.totalBlockedPrivateCount} 条私密'
              : '云端协同 · 脱敏供数');

    final metric = isLocal && tokensPerSecond != null && tokensPerSecond! > 0
        ? '${tokensPerSecond!.toStringAsFixed(1)} tok/s'
        : audit.formattedLatency;

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: theme.brightness == Brightness.dark ? darkBgColor : bgColor,
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: accentColor.withValues(alpha: 0.35)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  isLocal
                      ? Icons.verified_user_rounded
                      : Icons.cloud_done_rounded,
                  size: 13,
                  color: accentColor,
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: accentColor,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  metric,
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontSize: 10.5,
                    color: accentColor.withValues(alpha: 0.8),
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 14,
                  color: accentColor.withValues(alpha: 0.85),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// M8a · 弹出半屏「端云路由与隐私透视镜」，让用户与面试官直观查看本轮路由决策与真实外发边界。
Future<void> showRoutingInspectorSheet(
  BuildContext context, {
  required RoutingAuditRecord audit,
  ChatMessage? message,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => _RoutingInspectorContent(audit: audit, message: message),
  );
}

class _RoutingInspectorContent extends StatelessWidget {
  const _RoutingInspectorContent({required this.audit, this.message});

  final RoutingAuditRecord audit;
  final ChatMessage? message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isLocal = audit.isLocal;
    final accent = isLocal ? const Color(0xFF0F766E) : cs.primary;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 2, 18, 20),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      isLocal
                          ? Icons.verified_user_rounded
                          : Icons.hub_rounded,
                      color: accent,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '端云路由与隐私透视镜',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          isLocal
                              ? '本轮已由手机端侧独立完成 · 0 Bytes 上传云端'
                              : '本轮由云端 LangGraph 协同完成 · 私密数据已本地物理拦截',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: cs.outlineVariant),
                ),
                child: Column(
                  children: [
                    _kvRow(
                      context,
                      '执行引擎',
                      isLocal ? '📱 手机端侧模型（llama.cpp Metal）' : '☁️ 云端 LangGraph Agent',
                    ),
                    const Divider(height: 14),
                    _kvRow(context, '路由规则层', audit.ruleLayerLabel),
                    const Divider(height: 14),
                    _kvRow(context, '路由判定耗时', audit.formattedLatency),
                    const Divider(height: 14),
                    _kvRow(context, '判定依据', audit.reason),
                    const Divider(height: 14),
                    _kvRow(context, '本地检索后端', audit.ragBackend),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Text(
                '隐私防火墙边界',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: isLocal
                      ? const Color(0xFFECFDF5)
                      : cs.primaryContainer.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: accent.withValues(alpha: 0.3)),
                ),
                child: isLocal
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '外发云端字节数：0 Bytes',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: accent,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '本轮对话及命中的私密备忘均严格保留在手机本地 SQLite 与内存沙箱中，即使开启飞行模式也可稳定作答。',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '已拦截本地私密备忘 ${audit.blockedPrivateNotesCount} 条 · 私密记忆 ${audit.blockedPrivateMemoriesCount} 条',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: accent,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            audit.uploadedMemorySnippets.isEmpty
                                ? '实际外发云端的长期偏好摘要：无（0 条）'
                                : '实际外发云端的非敏感偏好摘要（${audit.uploadedMemorySnippets.length} 条）：',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: cs.onSurface,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          for (final snippet in audit.uploadedMemorySnippets)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text(
                                '• $snippet',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _kvRow(BuildContext context, String label, String value) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 92,
          child: Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: theme.textTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }
}
