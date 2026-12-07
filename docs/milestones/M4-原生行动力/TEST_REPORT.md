# M4 · 原生行动力自动化测试报告与真机实测边界（TEST_REPORT）

> **生成日期**：2026-12-07  
> **复现命令**：
> - 后端：`cd backend && uv run pytest -v`（**19/19 通过**）
> - 前端静态分析：`cd app && flutter analyze`（**0 issues**）
> - 前端单测与 Widget 测试：`cd app && flutter test`（**45/45 通过**）
> - M3 40 题评测回归：`cd app && dart run tool/run_m3_eval.dart`（**40/40 通过**）
> - iOS ARM64 原生编译：`cd app && flutter build ios --no-codesign`（**通过，20.1s，`Runner.app` 34.1 MB**）

---

## 一、自动化测试结果总览（共 64 项：全部绿灯）

| 套件 | 通过 / 总数 | 覆盖范围 | 说明 |
|---|---:|---|---|
| 后端 `pytest`（M1–M3 回归） | 12 / 12 | 健康检查、SSE 6 类事件、断网续传、取消止损、临时记忆注入、TTL 淘汰 | 全部绿灯，零回归 |
| 后端 `pytest`（M4 新增） | **7 / 7** | M4b 脱敏反查空闲、M4c SQLite `interrupt()` 审批、M4e 天气简报 API | 真实 LangGraph + `AsyncSqliteSaver` SQLite |
| 前端 `flutter test`（M1–M3.5 回归） | 25 / 25 | UTF-8 SSE 解析、M2 离线与断点续传下载、M3 40 题评测、M3.5 向量缓存 | 全部绿灯，零回归 |
| 前端 `flutter test`（M4 新增） | **20 / 20** | M4a 日历幂等与权限、M4b 空闲脱敏、M4c 审批 0/0/1/1、M4d 零网 OCR、M4e 撞车与空日程防编造 | Mock `MethodChannel` + `InMemory` 假仓库 + Widget 测试 |

---

## 二、M4 逐子期已通过的自动化测试明细（27 项新增）

### M4a · iOS 原生日历读写基座与权限中心（6 项通过）
文件：[app/test/m4a_calendar_test.dart](../../../app/test/m4a_calendar_test.dart)
1. ✅ `calling createEvent 3 times with the same idempotencyKey invokes EventKit only ONCE` — Mock `MethodChannel` 验证同一幂等键连调 3 次仅向 EventKit 写 1 条。
2. ✅ `permission denied returns guidable denied status without crashing and supports openAppSettings` — 拒权时状态机返回 `denied` + `needsSettingsGuidance=true` 不崩溃，且可触发跳转系统设置。
3. ✅ `missing native plugin (Android/non-iOS) degrades to unsupported without crash` — 捕获 `MissingPluginException` 优雅降级为 `unsupported`。
4. ✅ `InMemoryCalendarRepository supports CRUD, range filter and idempotency` — 内存仓库增删改查、时间过滤与幂等契约。
5. ✅ `NotesPage shows 3 tabs and permission guidance when denied` — 三 Tab（近期日程 / 私人备忘 / 长期记忆）与拒权引导 UI。
6. ✅ `SettingsPage shows system permission check card` — 设置页「系统权限检查」卡片展示与授权状态。

### M4b · 云端脱敏反查手机空闲时段（6 项通过）
后端：[backend/tests/test_m4b_free_slots.py](../../../backend/tests/test_m4b_free_slots.py)
1. ✅ `test_m4b_client_tool_request_interrupt_and_resume_flow` — LangGraph 触发 `interrupt()` 推 `action_required(client_tool_request)`，`/resume` 回传空闲后成功续跑输出 `done`。
2. ✅ `test_m4b_resume_rejects_calendar_title_in_free_slots_payload` — 回传 payload 夹带 `title`（无论外层或 `free_slots` 子项）被 Pydantic `extra="forbid"` 返回 `422` 硬拦截。
3. ✅ `test_m4b_client_tool_timeout_triggers_degraded_fallback` — 客户端超时未回传，服务端看门狗自动走降级提示并收尾。

前端：[app/test/m4b_free_slots_test.dart](../../../app/test/m4b_free_slots_test.dart)
4. ✅ `computes merged busy intervals complement and NEVER leaks event titles/locations/notes` — 区间合并求补 + 全天事件不占小时槽 + 序列化 JSON 零 `title/location/notes` 断言。
5. ✅ `ActionRequiredEvent parses client_tool_request frame on sealed SseEvent` — `sealed class SseEvent` 解析 `action_required`。
6. ✅ `ClientActionCoordinator returns timeout degraded status when calendar hangs` — 本地查询超时返回 `timeout` 降级状态。

### M4c · 高危删改审批闸门与双端幂等（4 项通过）
后端：[backend/tests/test_m4c_approval_interrupt.py](../../../backend/tests/test_m4c_approval_interrupt.py)
1. ✅ `test_m4c_delete_persists_interrupt_in_sqlite_and_enforces_0_0_1_1_matrix` — 使用**真实 SQLite `AsyncSqliteSaver`**，验证 `delete_calendar_event` 强制挂起存盘（重建图仍可读挂起态），且未确认=0、取消=0、确认=1、重复同幂等键确认仍=1（不二次调 LLM）。
2. ✅ `test_m4c_update_calendar_also_forces_high_risk_interrupt` — `update_calendar_event` 强制挂起并携带结构化 `before / after` 前后对比。

前端：[app/test/m4c_approval_test.dart](../../../app/test/m4c_approval_test.dart)
3. ✅ `coordinator guarantees: unconfirmed=0, cancel=0, approve=1, duplicate approve STILL=1` — 本地幂等表与内存锁保证 0 / 0 / 1 / 1 删除次数边界。
4. ✅ `HomeChatPage renders high-risk approval card and respects cancel vs confirm` — 对话流红色高危确认卡 Widget 渲染与点击确认后 1 次删除 + 续接流式回复。

### M4d · 离线截图 OCR 与残缺降级编辑（4 项通过）
前端：[app/test/m4d_ocr_test.dart](../../../app/test/m4d_ocr_test.dart)
1. ✅ `OcrScheduleParser parses structured Chinese appointment text accurately` — 医院预约单标题、时间、地点提取。
2. ✅ `OcrScheduleParser degrades malformed/garbled OCR text into editable draft` — 乱码与非法时间（`25:99`）不崩溃并标记 `isDegraded=true`。
3. ✅ `full screenshot OCR -> parse -> calendar save makes ZERO network requests (intercepting HTTP client)` — 注入一发请求即 `fail()` 的拦截型假 `http.Client`，验证选图→解析→写入日历全程 **0 网络请求**。
4. ✅ `malformed OCR degrades into manually editable card and saves user-edited title offline` — 残缺结果降级为可手动编辑卡片，手改标题后离线写入日历。

### M4e · 主动式晨间简报与确定性排雷（7 项通过）
后端：[backend/tests/test_m4e_brief_weather.py](../../../backend/tests/test_m4e_brief_weather.py)
1. ✅ `test_m4e_brief_weather_parses_open_meteo_daily_payload` — 解析 Open-Meteo `daily` 最高/最低温、降水概率、降水量、WMO 码。
2. ✅ `test_m4e_brief_weather_returns_503_on_upstream_failure` — 上游超时返回 `503` 供前端降级。

前端：[app/test/m4e_morning_brief_test.dart](../../../app/test/m4e_morning_brief_test.dart)
3. ✅ `CalendarConflictDetector: 10:00-11:00 and 11:00-12:00 touching back-to-back is NOT a conflict` — 首尾相接不误报撞车。
4. ✅ `CalendarConflictDetector: detects true overlaps and ignores all-day events` — 准确算出重叠 30 分钟且忽略全天事件。
5. ✅ `WeatherAdvisoryRule enforces deterministic umbrella thresholds (39% vs 40%)` — 固定阈值 39% 不带伞、40% 带伞、WMO 雨码必带伞。
6. ✅ `MorningBriefAnalyzer NEVER fabricates events when calendar is empty` — 空日历强制输出「今日暂无安排的日程」，严禁编造虚构会议。
7. ✅ `HomeChatPage Morning Brief button renders conflict red badge, umbrella badge and offline empty state` — 顶部「今日简报」入口与红标撞车/带伞卡片渲染。

---

## 三、自动化未覆盖、必须由你在 iPhone 真机实测的环节

> 原因说明：自动化单测在 Mac 上通过 Mock `MethodChannel` 与 Fake LLM 验证**协议、状态机、边界与 UI 逻辑**，`flutter build ios --no-codesign` 仅验证 **Swift 编译与框架链接**；以下 6 类与真实 iOS 系统/真实云端 LLM 强耦合的运行效果，必须插线连 iPhone 后实测：

| # | 真机实测项 | 自动化无法替代的原因 | 重点观察什么 |
|---|---|---|---|
| 1 | **iOS 17+ EventKit 权限弹窗与系统设置跳转（M4a）** | 只有真实 iOS 系统才会按 `Info.plist` 弹系统授权框并校验 `requestFullAccessToEvents` | 弹窗中文说明是否清晰、拒权后点「前往系统设置」能否正常跳回 |
| 2 | **写入/修改/删除后与系统「日历」App 的真实同步（M4a/M4c）** | 单测用的是内存假仓库，未真实调用 `EKEventStore.save / remove` | 写入的时间/时区（+08:00）是否准确、修改/删除后原生「日历」是否实时变化 |
| 3 | **`PHPicker` 选图 + Apple `Vision` 离线中文 OCR 真实识别质量（M4d）** | 单测用 `FakeOcrRepository` 注入文本，未跑真机 Vision 引擎 | 飞行模式下微信群聊/医院预约单/机票截图的识别速度、换行排序与错字率 |
| 4 | **真实云端 LLM 触发 `get_calendar_free_slots` 与 `delete/update_calendar_event`（M4b/M4c）** | 单测用 Fake LLM 固定发 `tool_calls`，真实模型（如 Qwen2.5-7B）是否稳定填对工具参数需实测 | 多轮自然语言下是否稳定命中工具；后端日志中确认零真实日程标题出现 |
| 5 | **真实 Open-Meteo 网络拉取与飞行模式切换（M4e）** | 单测 Mock 了 Open-Meteo 响应 | 真机连本地 FastAPI 后端拉取当日真实天气，再开飞行模式点「今日简报」看离线降级是否流畅 |
| 6 | **M3.5 真端侧 `bge-small-zh-v1.5` 25MB 模型下载与实机检索手感** | `llama.xcframework` 无 simulator 切片，仅验证过编译与 Dart 逻辑 | 设置页下载 25.2 MB 模型后，跨词问本地隐私备忘的实际召回准度与耗时 |
