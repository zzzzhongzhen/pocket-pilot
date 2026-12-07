# M6 · 技术规格与模块设计（SPEC）

---

## 一、M6a · 动态人物形象、今日总览与去工程化

### 1.1 高清动态形象（`PilotAvatarWidget`）
- 资源路径：`app/assets/avatar/pilot_avatar.png`（在 `pubspec.yaml` 注册 `flutter.assets`）；
- 状态枚举 `PilotAvatarMood`：`idle`（柔和呼吸浮动 3.2s 周期）、`thinking`（靛蓝旋转/脉冲光环）、`listening`（随 `speechLevel` 0.0~1.0 动态缩放声波环）、`alert`（存在撞车或过期提醒时展示暖橙脉冲提示点）；
- 兼容单测环境：在 `flutter test` 或资源异常时通过 `errorBuilder` 优雅回退为精致渐变图标，绝不抛异常。

### 1.2 首页今日总览（`TodayOverviewPanel`）
- 数据源：监听 `calendarProvider`（今日与未来 7 天日程 + `CalendarConflictDetector` 撞车检测）、`reminderProvider`（未完成与过期提醒列表，M6b 接入后实时联动）、`morningBriefWeather`（今日温度与带伞判定）；
- 交互：
  - 支持「折叠/展开」切换（有消息后可一键收起至紧凑单行摘要条，释放对话空间）；
  - 展示 3 张精简指标卡（`日程` / `待办提醒` / `天气`）与 1 组快捷动作胶囊（`今日排雷` / `语音速记` / `截图析日程` / `记一条备忘`）。

### 1.3 对话气泡去工程化净化（`MessageDisplaySanitizer`）
- 纯函数 `MessageDisplaySanitizer.stripProtocolBlocks(String raw)`：自动移除回复中供客户端解析的 ` ```json ... "action": "save_note" / "multi_action" ... ``` ` 机器指令块，保留人类可读正文与普通技术代码块；
- `MessageDisplaySanitizer.friendlyToolLabel(String toolName, {bool completed})`：将英文工具名映射为自然中文动作标签（如 `get_calendar_free_slots` → `检查手机空闲时段（已脱敏）`、`search_calendar_events` → `本地检索匹配日程`、`create_calendar_event` → `准备写入系统日历`、`create_reminder` → `准备写入系统提醒事项`）。

---

## 二、M6b · iOS 提醒事项、低摩擦入口与日历检索闭环

### 2.1 iOS 原生提醒事项（`NativeActionPlugin.swift`）
- `Info.plist` 增加 `NSRemindersFullAccessUsageDescription` 与 `NSRemindersUsageDescription`；
- 复用 `eventStore = EKEventStore()`，使用 iOS 17+ `requestFullAccessToReminders`（兼容旧版 `requestAccess(to: .reminder)`）；
- 串行队列 `reminderQueue` 处理 `listReminders`、`createReminder`、`completeReminder`、`snoozeReminder`、`deleteReminder`，全部主线程回调。

### 2.2 低摩擦快捷入口（方案 1 · 零签名坑）
- **URL Scheme 深链**：`Info.plist` 注册 `CFBundleURLTypes` (`pocketpilot`)，`AppDelegate.swift` 捕获 `open url` 并通过 `com.pocketpilot/deep_link` EventChannel / 缓存初始链接传递给 Dart `DeepLinkService`；
- **iOS 16+ `AppIntents`（`app/ios/Runner/PocketPilotIntents.swift`）**：
  - `QuickVoiceCaptureIntent`：打开 App 并触发 `pocketpilot://voice`；
  - `QuickCaptureTextIntent`（接收文本参数，可在 iOS 快捷指令共享表单接收来自微信/Safari 的选中文本）：触发 `pocketpilot://capture?text=...`；
  - `MorningBriefIntent`：触发 `pocketpilot://brief`；
  - `PocketPilotShortcuts: AppShortcutsProvider` 自动暴露给 Siri、锁屏小组件与快捷指令 App。
- **纯本地剪贴板智能感知（`ClipboardIntentDetector`）**：
  - App 从后台切回前台（`AppLifecycleState.resumed`）时读取剪贴板纯文本，**100% 本地正则**判断是否像日程通知/待办（含时间/日期词 + 事项动词或会议/医院/高铁关键词，且去重防重复打扰）；
  - 命中后在首页顶部弹出轻提示胶囊「检测到日程/待办文本，一键解析？」，点确定才填入并触发解析，点关闭则记忆已忽略哈希不再提示。

### 2.3 云端日历检索补齐改删闭环
- 后端 `backend/app/tools/client_tools.py` 新增只读客户端工具 `search_calendar_events(query, start_date, end_date)` 与 `create_reminder(title, due_iso, notes)`；
- `backend/app/schemas/chat.py` 新增 `CalendarEventMatchItem` 与 `CalendarSearchToolResult`（严格校验，仅返回必要匹配项）；
- 前端 `ClientActionCoordinator` 响应 `search_calendar_events` 在本地按关键词/日期匹配真实 `CalendarEvent` 返回候选列表，让云端随后能携带真实 `event_id` 发起 `update_calendar_event` / `delete_calendar_event` 高危审批卡！

---

## 三、M6c · 多意图组合行动卡（Multi-Action Bundle）

### 3.1 结构化多意图解析（`MultiActionBundle`）
- 支持从云端/端侧回复或本地剪贴板/语音一句话中拆解出一个 `MultiActionBundle`：
  - `calendarEvents`: 0..N 条待写系统日历草稿（自动运行 `CalendarConflictDetector` 标出冲突）；
  - `reminders`: 0..N 条待写系统提醒事项草稿（带截止时间与提前提醒）；
  - `memories`: 0..N 条待沉淀长期记忆/私人备忘（隐私自动标记 `isPrivate=true`）。
- 两种来源无缝统一：
  1. 云端/端侧 LLM 输出标准 `multi_action` JSON 块（由 `MessageDisplaySanitizer` 隐藏原 JSON，渲染为 `MultiActionBundleCard`）；
  2. 本地确定性复合拆解器 `MultiActionLocalParser`（离线或剪贴板/语音秒拆，保证断网也能拆解“日程 + 提前提醒 + 顺便记一下”复合句！）。
- 用户在 `MultiActionBundleCard` 中可逐项勾选/取消，点击 **「一键全部落地」** 并行写入 iOS 日历、iOS 提醒事项与本地 SQLite 长期记忆/备忘，每项独立展示幂等成功状态。
