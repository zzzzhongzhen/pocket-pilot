# M8 · 可视化今日时间轴驾驶舱 & 端云智能路由透视镜（API 与内部契约）

> M8 为纯端侧可视化、路由审计遥测与体验重塑阶段，不修改云端 HTTP/SSE 外部接口协议，100% 兼容 M1–M7 后端服务。

## 1. 客户端内部契约增量

### 1.1 `ChatStreamHandle`
```dart
class ChatStreamHandle {
  final Stream<SseEvent> stream;
  final Future<void> Function() cancel;
  final RouteDecision? routeDecision;
  final Future<List<String>>? recalledMemoriesFuture;
  final Future<RoutingAuditRecord>? routingAuditFuture; // M8a 新增
}
```

### 1.2 `TodayOverviewPanel`
```dart
TodayOverviewPanel(
  ...,
  onResolveConflicts: VoidCallback?, // M8b 新增：点击时间轴「消冲突」直达 AI 重排
)
```

### 1.3 `DemoScenarioSeeder`
- 新增常量：`DemoScenarioSeeder.highlightPrivacyPrompt = '帮我查下家里门禁和 WiFi 密码'`
- `seed(...)` / `clear(...)` 新增可选 `LocalNotesRepository? notesRepository`，按 `[Demo]` 标记幂等写入与清理演示私密备忘。
