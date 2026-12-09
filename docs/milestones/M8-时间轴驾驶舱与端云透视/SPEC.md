# M8 · 可视化今日时间轴驾驶舱 & 端云智能路由透视镜（SPEC）

## 1. 模块设计与边界

### 1.1 端云路由审计模型（`app/lib/models/routing_audit.dart`）
```dart
class RoutingAuditRecord {
  final RouteTarget target;                // local | cloud
  final String ruleLayer;                  // L1-privacy | L1-offline | L1-realtime | L2-complex | L2-simple
  final String reason;                     // 中文判定理由
  final int latencyUs;                     // 路由判定耗时（微秒）
  final double complexityScore;            // L2 复杂度分值（0.0 ~ 1.0）
  final bool privacyLocked;                // 是否命中隐私硬锁
  final int blockedPrivateNotesCount;      // 本次物理拦截的私密备忘条数
  final int blockedPrivateMemoriesCount;   // 本次物理拦截的私密记忆条数
  final List<String> uploadedMemorySnippets; // 实际上传云端的脱敏偏好摘要（端侧必为空）
  final String ragBackend;                 // bge-small-zh-v1.5 神经向量 | 本地词法哈希 | 未触发检索
}
```
- `ChatStreamHandle` 新增可选字段 `Future<RoutingAuditRecord>? routingAuditFuture`；
- `HybridRouterEngine` 在检索和隐私过滤阶段同步统计 `blockedPrivateNotesCount`、`blockedPrivateMemoriesCount` 和 `uploadedMemorySnippets` 并完成 `routingAuditCompleter`；
- `ChatNotifier` 监听 `handle.routingAuditFuture` 写回对应 `ChatMessage.routingAudit`，确保旧的 `MockChatEngine` / `SseChatClient` 零破坏兼容。

### 1.2 端云分流徽章与透视镜（`app/lib/widgets/routing_inspector_sheet.dart`）
- `RoutingBadgeChip`：渲染在助手气泡顶部；
  - 端侧：`Color(0xFF0F766E)` 翡翠绿护盾 + `端侧本地 · 0 上传`；
  - 云端：`cs.primary` 靛蓝云标 + `云端协同`（若拦截私密条目数 > 0 则附 `· 已拦截 N 条私密`）。
- `showRoutingInspectorSheet(context, audit: ..., message: ...)`：弹出可滚动圆角 Bottom Sheet，分区展示：
  1. 决策概览（目标引擎、规则层、路由耗时、复杂度分值、检索后端）；
  2. 隐私防火墙边界（端侧 `0 Bytes 外发` 绿盾证明 / 云端已拦截私密备忘与记忆计数）；
  3. 实际外发云端上下文明细（逐条展示或标明空载荷）。

### 1.3 可视化今日时间轴驾驶舱（`app/lib/widgets/today_timeline_strip.dart`）
- 嵌入 `TodayOverviewPanel` 展开态（在三联指标卡片下方）；
- 计算所有参与 `CalendarConflict` 的 `eventId` 集合 `conflictingIds`；
- 按 `start` 升序最多展示 4 条今日日程（超出展示 `+N 场` 提示），每条呈现：
  - 左侧竖向时间轴色条（冲突红色 `#DC2626` / 正常主色 `#4F46E5`）；
  - 时间区间（`HH:mm–HH:mm`）+ 标题 + 地点 + `撞车` 红标（如命中）；
- 存在冲突时右侧展示一键胶囊按钮「消冲突」，触发 `onResolveConflicts` 回调直发重排指令；无冲突且有日程时展示绿色 `✓ 今日 0 冲突`。

### 1.4 Demo 剧本增强与双场景对比入口
- `DemoScenarioSeeder.seed/clear` 新增可选参数 `LocalNotesRepository? notesRepository`（向后兼容旧调用），幂等写入/清理 `[Demo] 家里门禁与 WiFi 密码提示`。
- 首页空态欢迎区并排展示「🔒 端侧隐私秒查」与「☁️ 端云智能重排」两张旗舰对比卡。
