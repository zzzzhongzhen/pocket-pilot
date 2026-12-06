# M4 · 原生行动力技术规格与模块设计（SPEC）

> 对应 PRD：[PRD.md](./PRD.md) ｜ 接口与通信协议：[API.md](./API.md)

---

## 一、总体架构与数据流

M4 在不破坏 M1–M3 分层的前提下，新增**一条 iOS 原生行动通道**（`NativeActionPlugin`）和**一条云端双向工具/审批回环**（LangGraph `interrupt()` ↔ SSE `action_required` ↔ `POST /runs/{run_id}/resume`）：

```text
┌─────────────────────────────────────────────────────────────────────────┐
│                       Flutter App (iOS Only in M4)                      │
│                                                                         │
│  [HomeChatPage]     [NotesPage (3 Tabs)]      [SettingsPage]            │
│   ├─ 选图按钮(M4b)    ├─ Tab1: 近期日程(M4a)    └─ 权限检查卡(M4a)        │
│   ├─ 今日简报(M4e)    ├─ Tab2: 私人备忘(M2)                              │
│   └─ 审批/草案卡      └─ Tab3: 长期记忆(M3)                              │
│          │                                                              │
│          ▼                                                              │
│  [ChatNotifier] ──▶ [ChatEngine] (HybridRouterEngine / SseChatClient)   │
│          │                  │  ▲                                        │
│          │                  │  │ SSE: status/tool/delta/action_required │
│          │                  ▼  │ POST /chat & POST /runs/{id}/resume    │
│          │        [ClientActionCoordinator]                             │
│          │          ├─ 审批执行 + 本地幂等表 (M4c)                        │
│          │          └─ FreeSlotCalculator 脱敏求补 (M4d)                 │
│          ▼                                                              │
│  [MorningBriefAnalyzer (固定代码: 撞车+带伞)] (M4e)                       │
│          │                                                              │
│          ▼                                                              │
│  [CalendarRepository] & [OcrRepository]   ◄── 测试注入 InMemory/Fake    │
│          │ MethodChannel: com.pocketpilot/native_actions                │
└──────────┼──────────────────────────────────────────────────────────────┘
           ▼
┌─────────────────────────────────────────────────────────────────────────┐
│               iOS Native: NativeActionPlugin.swift                      │
│  ├─ EventKit (EKEventStore): 权限 / 查询 / 创建 / 修改 / 删除 (M4a)       │
│  ├─ PHPickerViewController: 隐私单图选择 (M4b)                            │
│  └─ Vision (VNRecognizeTextRequest): 100% 离线中英文 OCR (M4b)           │
└─────────────────────────────────────────────────────────────────────────┘

           ▲  HTTPS (严禁图片原图 / 严禁日程标题)
           ▼
┌─────────────────────────────────────────────────────────────────────────┐
│                 FastAPI + LangGraph Backend                             │
│  ├─ POST /api/v1/chat               (复用 M1/M3，支持新工具集)           │
│  ├─ POST /api/v1/runs/{run_id}/resume  (M4c/M4d: 恢复 interrupt 图态)   │
│  ├─ GET  /api/v1/runs/{run_id}/events  (复用 M3 Last-Event-ID 续传)     │
│  ├─ GET  /api/v1/brief/weather         (M4e: Open-Meteo daily 气象指标) │
│  └─ LangGraph Agent Graph (SQLite Checkpointer)                         │
│       ├─ chat ──▶ tools (服务端工具: time/weather)                       │
│       └─ chat ──▶ client_action_node (固定调用 langgraph.types.interrupt)│
│             ├─ 改/删日历 -> 强制 approval 审批挂起 (M4c)                  │
│             ├─ 增日历   -> 确认卡挂起 (M4c)                              │
│             └─ 查空闲   -> client_tool 静默脱敏反查挂起 (M4d)            │
└─────────────────────────────────────────────────────────────────────────┘
```

---

## 二、核心模块与边界设计

### 1. iOS 原生插件：`NativeActionPlugin.swift`（M4a + M4b）

- **文件位置**：`app/ios/Runner/NativeActionPlugin.swift`
- **注册方式**：复用 Flutter 3.50+ 隐式引擎注册机制，在 `app/ios/Runner/AppDelegate.swift` 的 `didInitializeImplicitFlutterEngine` 中通过 `engineBridge.pluginRegistry.registrar(forPlugin: "NativeActionPlugin")` 注册。
- **独立通道**：`MethodChannel("com.pocketpilot/native_actions")`，与 `LocalLlmPlugin`（`com.pocketpilot/local_llm`）职责完全隔离。
- **EventKit 细节（M4a）**：
  - 单例持有 `EKEventStore()`；读写操作在后台串行队列 `calendarQueue` 执行，回调结果统一 `DispatchQueue.main.async` 返回。
  - iOS 17+ 使用 `requestFullAccessToEvents(completion:)` 与 `EKEventStore.authorizationStatus(for: .event)`（判断 `.fullAccess` / `.writeOnly` / `.denied` / `.restricted` / `.notDetermined`）；低版本回退 `requestAccess(to: .event)`。
  - `Info.plist` 新增：
    - `NSCalendarsFullAccessUsageDescription`（iOS 17+ 必填）
    - `NSCalendarsUsageDescription`（向下兼容）
  - 写入/修改时返回 EventKit 稳定 `eventIdentifier`（`String`），全天事件显式标记 `isAllDay: Bool`。
- **PHPicker + Vision OCR 细节（M4b）**：
  - `pickAndRecognizeText`（或拆分为 `pickImage` + `recognizeText(imagePath)`，**推荐单步原语 `pickAndRecognizeText` 优先，同时保留 `recognizeText(imagePath)` 供原生单测**）：
    - 使用 `PHPickerViewController`（`selectionLimit = 1`, `filter = .images`），无需 `NSPhotoLibraryUsageDescription` 全库权限；
    - 选中图片后直接在原生内存读取 `CGImage`（不写入永久目录，若需临时文件则在 `defer` 块中立即删除），在后台队列运行 `VNRecognizeTextRequest`：
      - `recognitionLevel = .accurate`
      - `recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]`
      - `usesLanguageCorrection = true`
    - 按 `boundingBox.origin.y` 从上到下（降序）、`x` 从左到右（升序）拼接识别行，返回纯文本与平均置信度给 Dart；**图片字节永远不离开 Swift 临时作用域，物理杜绝图片入网**。

### 2. Dart 层仓库抽象：`CalendarRepository` & `OcrRepository`（M4a + M4b）

- **`CalendarRepository`**（`app/lib/services/calendar_repository.dart`）：
  ```dart
  enum CalendarPermissionStatus { granted, denied, notDetermined, restricted, unsupported }

  abstract interface class CalendarRepository {
    Future<CalendarPermissionStatus> getPermissionStatus();
    Future<CalendarPermissionStatus> requestPermission();
    Future<void> openAppSettings();
    Future<List<CalendarEventItem>> listEvents({
      required DateTime start,
      required DateTime end,
    });
    Future<CalendarEventItem> createEvent(CalendarEventDraft draft);
    Future<CalendarEventItem> updateEvent(String eventId, CalendarEventDraft draft);
    Future<void> deleteEvent(String eventId);
  }
  ```
  - `MethodChannelCalendarRepository`：调用 `com.pocketpilot/native_actions`，在非 iOS 平台捕获 `MissingPluginException` 并优雅返回 `CalendarPermissionStatus.unsupported` / 抛结构化 `NativeActionException('UNSUPPORTED_PLATFORM', ...)`。
  - `InMemoryCalendarRepository`：纯内存实现，供全量 `flutter test` 与 Widget 测试零原生依赖运行。
- **`OcrRepository`**（`app/lib/services/ocr_repository.dart`）：
  - `MethodChannelOcrRepository`（调用 `pickAndRecognizeText`）与 `FakeOcrRepository`（测试注入模拟 OCR 文本）。
  - 配套纯 Dart 的 `OcrScheduleParser`：先做确定性正则/时间归一化提取（兜底离线无模型场景），再结合端侧 LLM 结构化 JSON 草案提取，产出 `ScreenshotParseResult(rawText, eventDrafts, noteDrafts)`。

### 3. `ChatEngine` 与 SSE `sealed class` 最小增量扩展（M4c + M4d）

- **`app/lib/models/chat_event.dart`**：
  - 在 `sealed class SseEvent` 上**仅新增 1 个事件子类** `ActionRequiredEvent`（对应后端 `event: "action_required"`）：
    - `actionId: String`（唯一动作 ID）
    - `kind: ActionRequiredKind`（`approval` | `clientTool`）
    - `tool: String`（如 `update_calendar_event` / `delete_calendar_event` / `create_calendar_event` / `get_calendar_free_slots`）
    - `idempotencyKey: String`
    - `args: Map<String, dynamic>`（含 `before` / `after` 对比或 `start_date` / `end_date` 查询窗口）
    - `summary: String`（供审批卡展示的人类可读说明）
- **`app/lib/services/chat_engine.dart`**：
  - 保留 `sendMessage(...)` 签名 100% 不变；
  - 新增可选扩展方法 `ChatStreamHandle? resumeAction({required String runId, required String threadId, required String actionId, required String idempotencyKey, required Map<String, dynamic> result})`（或通过 `ResumableChatEngine` 子接口，让 `SseChatClient` 与 `HybridRouterEngine` 实现，`LocalLlmChatEngine` 零改动），恢复后的响应流依然返回标准 `ChatStreamHandle`（`Stream<SseEvent>`），无缝复用 `ChatNotifier` 现有事件渲染逻辑与 `Last-Event-ID` 断点续传。

### 4. 服务端 LangGraph `interrupt()` 强制审批与 Client-Side Tool 图设计（M4c + M4d）

- **为什么不靠 Prompt，而在图节点强行 `interrupt()`**：
  - 在 `backend/app/agent/graph.py` 中，将工具分为两类：
    1. **服务端直接执行工具（`SERVER_TOOLS`）**：`get_current_time`、`get_weather`（继续由 `ToolNode(SERVER_TOOLS)` 直接执行）。
    2. **客户端执行工具（`CLIENT_TOOLS`）**：
       - 高危写工具（`update_calendar_event`、`delete_calendar_event`）→ `requires_approval = True`；
       - 一般写工具（`create_calendar_event`）→ `requires_approval = True`；
       - 只读脱敏工具（`get_calendar_free_slots`）→ `requires_approval = False`（`kind = "client_tool"`）。
  - 当 `chat_node` 产出的 `AIMessage.tool_calls` 中包含任意 `CLIENT_TOOLS` 时，条件路由 `route_after_chat` **强制路由到 `client_action_node`**（绝不进入无拦截执行路径）。
  - `client_action_node` 内部针对每个 client tool call **调用 `langgraph.types.interrupt(interrupt_payload)`**：
    - `interrupt()` 立即把图状态保存到 SQLite Checkpointer（`thread_id`）并退出当前图执行步；
    - `_produce_run_events` 检测到图状态存在 `__interrupt__` 后，通过现有 SSE 通道发出 `event: action_required` 帧并正常结束本次 HTTP 流（**不发 `done` 帧**，改为挂起等待，或以 `status(stage="waiting_action")` + `action_required` 收尾，详见 [API.md](./API.md)）。
  - 当手机端完成审批或本地空闲计算后，调用 `POST /api/v1/runs/{run_id}/resume`：
    - 后端校验 `run_id` / `thread_id` / `action_id` 与幂等缓存（`idempotency_key`），避免重复恢复；
    - 使用 `graph.astream_events(Command(resume=resume_payload), config={"configurable": {"thread_id": thread_id}}, version="v2")` 恢复图执行；
    - `client_action_node` 拿到 `resume_payload`：
      - 若 `approved == False`：写入 `ToolMessage(content="用户已取消该日历操作，未做任何修改。", tool_call_id=...)`；
      - 若 `approved == True` 或 `client_tool` 成功：写入脱敏后的 `ToolMessage(content=json_result, tool_call_id=...)`；
    - 图自动回到 `chat_node`，由 LLM 基于真实工具结果生成最终回复并推 `delta` → `done`。
- **手机端本地幂等防护（M4c）**：
  - 在 `pocket_pilot_local.db`（升级至 v4，或独立轻量表 `executed_actions(idempotency_key TEXT PRIMARY KEY, result_json TEXT, created_at INTEGER)`）记录已执行的日历写操作结果；
  - 用户连点【确认】或弱网重发 `/resume` 时，直接命中本地幂等记录返回上次结果，**绝不二次调用 EventKit 写入或重复删除**。

### 5. 本地空闲时段脱敏计算器：`FreeSlotCalculator`（M4d）

- **文件位置**：`app/lib/services/free_slot_calculator.dart`（纯 Dart，零外部依赖，100% 单元测试覆盖）。
- **算法步骤**：
  1. 接收请求窗口 `[startDate, endDate]`、每日可约时间段（默认 `09:00–21:00`，可由工具参数覆盖）、最小时长阈值（默认 `30` 分钟）。
  2. 从 `CalendarRepository.listEvents` 拉取该区间全部日程；**全天事件默认不阻塞具体小时段（除非标记为 busy，MVP 阶段忽略 `isAllDay == true` 避免节假日/生日把整天清空，并记录 `all_day_count`）**。
  3. 将所有忙碌区间 `[event.start, event.end]` 裁剪到当日可约窗口内，按 `start` 排序并做标准区间合并（Merge Intervals）。
  4. 对当日窗口求合并忙碌区间的补集，过滤掉 `< minDurationMinutes` 的碎片空隙。
  5. 输出 `FreeSlotReport(freeSlots: List<TimeSlot>, busyEventCount: int, timezone: String)`——**数据结构本身不包含 `title / location / notes / attendees` 字段**，配合后端 Pydantic `extra="forbid"` 形成端云双保险。

### 6. 确定性晨间简报分析器：`MorningBriefAnalyzer`（M4e）

- **文件位置**：
  - 规则引擎：`app/lib/services/morning_brief_analyzer.dart`（纯 Dart 确定性代码）
  - 后端天气日预报：`backend/app/tools/basic_tools.py` + `backend/app/api/brief.py`（`GET /api/v1/brief/weather?city=深圳`）
- **固定代码判断规则（绝不交给 LLM 自行判断）**：
  1. **`CalendarConflictDetector.detect(List<CalendarEventItem> events)`**：
     - 过滤掉 `isAllDay == true` 的事件，按 `(start, end)` 升序排列；
     - 对所有有序对 `(i, j)`（`i < j`），若 `events[j].start.isBefore(events[i].end)`：
       - 计算精确重叠时长 `overlapEnd = min(events[i].end, events[j].end)`，`overlapMinutes = overlapEnd.difference(events[j].start).inMinutes`；
       - 当 `overlapMinutes > 0` 时输出 `CalendarConflict(first, second, overlapMinutes)`（头尾刚好相接 `overlapMinutes == 0` **不判定为撞车**）；
     - 若相邻事件 `0 <= gapMinutes <= 15` 且无重叠，输出 `TightTransition(first, second, gapMinutes)` 作为柔和提示。
  2. **`WeatherAdvisoryRule.evaluate(DailyWeatherSnapshot weather)`**：
     - WMO 降雨/雷暴码集合：`{51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 71, 73, 75, 77, 80, 81, 82, 85, 86, 95, 96, 99}`；
     - **固定判定公式**：
       ```text
       need_umbrella = (weathercode in RAIN_SNOW_CODES)
                    || (precipitation_probability_max >= 40)
                    || (precipitation_sum_mm >= 0.5)
       ```
     - 输出 `WeatherAdvisory(needUmbrella, reason, tempMinC, tempMaxC, clothingTip)`。
  3. **LLM 职责边界**：
     - 卡片顶部由 Flutter 直接渲染 `MorningBriefSignals`（撞车红标、带伞蓝标、今日时间轴）；
     - 仅在用户在线或端侧模型就绪时，调用一次短提示词把确定性信号润色成 3–4 句晨间播报；Prompt 显式注入已判定事实（如 `是否撞车: 是(14:00-15:00 与 14:30-15:30 重叠30分钟)`、`是否带伞: 是(降水概率65%)`），LLM 仅做语言串联。

---

## 三、分期改动文件清单与自动化测试矩阵

| 子期 | 主要新增/修改文件 | 对应自动化测试（必跑项） |
|---|---|---|
| **M4a** | `app/ios/Runner/NativeActionPlugin.swift`, `AppDelegate.swift`, `Info.plist`<br>`app/lib/models/calendar_event.dart`, `app/lib/services/calendar_repository.dart`, `app/lib/providers/calendar_provider.dart`<br>`app/lib/pages/notes_page.dart` (3 Tab), `app/lib/pages/settings_page.dart` | `app/test/m4a_calendar_test.dart`：<br>1. `InMemoryCalendarRepository` CRUD 与时间区间查询<br>2. 权限拒绝/未授权/不支持平台（Android）降级状态机<br>3. 三 Tab 行动页 Widget 切换与日程列表渲染 |
| **M4b** | `app/ios/Runner/NativeActionPlugin.swift` (PHPicker + Vision)<br>`app/lib/services/ocr_repository.dart`, `app/lib/services/ocr_schedule_parser.dart`<br>`app/lib/pages/home_chat_page.dart`, `app/lib/providers/chat_provider.dart` | `app/test/m4b_ocr_test.dart`：<br>1. `OcrScheduleParser` 解析微信群聊/预约单/车票文本<br>2. 含隐私词 OCR 文本强制锁本地（零云端请求）<br>3. 截图解析确认卡写入日历与防重复写入 Widget 测试 |
| **M4c** | `backend/app/schemas/chat.py`, `backend/app/tools/client_tools.py`, `backend/app/agent/graph.py`, `backend/app/api/chat.py`, `backend/app/api/run_store.py`<br>`app/lib/models/chat_event.dart`, `app/lib/services/chat_engine.dart`, `app/lib/services/sse_chat_client.dart`, `app/lib/services/hybrid_router_engine.dart`, `app/lib/services/client_action_coordinator.dart`, `app/lib/storage/local_memory_store.dart` (v4 幂等表), `app/lib/providers/chat_provider.dart`, `app/lib/pages/home_chat_page.dart` | `backend/tests/test_m4c_interrupt.py`：<br>1. `update/delete_calendar_event` 必然触发 `interrupt()` 挂起<br>2. `/resume` 批准与拒绝双路径恢复并输出 `done`<br>3. 重复 `idempotency_key` 幂等不二次恢复<br>`app/test/m4c_approval_test.dart`：<br>1. `ActionRequiredEvent` SSE 帧解析与 `sealed` 穷尽<br>2. 审批卡确认/取消/防连点幂等不重复调 `CalendarRepository` |
| **M4d** | `backend/app/tools/client_tools.py`, `backend/app/schemas/chat.py`<br>`app/lib/services/free_slot_calculator.dart`, `app/lib/services/client_action_coordinator.dart` | `app/test/m4d_free_slots_test.dart`：<br>1. `FreeSlotCalculator` 空日程/重叠合并/全天事件/窗口裁剪<br>2. 脱敏序列化断言（payload 严禁含 `title/location/notes`）<br>`backend/tests/test_m4d_free_slots.py`：<br>1. `get_calendar_free_slots` 中断→回传空闲→接续 `get_weather` 生成回复<br>2. `/resume` 载荷携带非法 `title` 字段被 Pydantic `extra="forbid"` 返回 `422` |
| **M4e** | `backend/app/api/brief.py`, `backend/app/tools/basic_tools.py`, `backend/app/main.py`<br>`app/lib/services/morning_brief_analyzer.dart`, `app/lib/providers/brief_provider.dart`, `app/lib/pages/home_chat_page.dart` | `app/test/m4e_morning_brief_test.dart`：<br>1. `CalendarConflictDetector` 重叠/头尾相接/嵌套/全天过滤/紧邻提醒<br>2. `WeatherAdvisoryRule` WMO 码、降水概率 39% vs 40%、降水量阈值<br>3. `MorningBriefCard` 在线与离线降级 Widget 渲染<br>`backend/tests/test_m4e_brief_weather.py`：<br>1. Open-Meteo `daily` 解析与异常兜底 |

---

## 四、非功能性约束、子期完成门禁（DoD）与风险控制

1. **子期完成强制门禁（M4a–M4e 每期必做）**：
   - 对应自动化测试全部绿灯（`cd backend && uv run pytest`、`cd app && flutter analyze && flutter test`）；
   - 若涉及 Swift/iOS 改动，`cd app && flutter build ios --no-codesign` 编译通过；
   - **必须更新 [docs/踩坑与难点记录.md](../../踩坑与难点记录.md)**，按 4 段式（`现象 → 定位过程 → 根因 → 解决与权衡`）沉淀本子期遇到的踩坑、难点与核心技术/产品设计细节后，方可宣布该子期完成并进入下一子期。
2. **Checkpointer 并发与挂起超时**：LangGraph `interrupt()` 依赖 `thread_id` 状态持久化；审批等待本身不受单次 SSE 180 秒运行超时限制（挂起时释放 SSE 连接，用户 10 分钟后点击确认仍可凭 `thread_id` + `run_id` 恢复；超过 24 小时或过期 `run_id` 返回 `409/404` 清晰提示）。
3. **Android 兼容降级**：Android 端不注册 `NativeActionPlugin`，所有调用在 Dart 桥接层安全捕获 `MissingPluginException` 并展示「当前仅支持 iOS 系统日历/离线 OCR」，确保全平台代码编译与测试绿色通过。
