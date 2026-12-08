# M7 · 深度多步规划与智能重排 Agent（SPEC）

## 1. 系统架构升级：Plan → Execute → Verify → Approval

```text
START
  └─► planner（拆解初始结构化步骤，写入 state.plan_steps）
        └─► chat（LLM 结合长期偏好、已有日程快照与上轮反思反馈进行工具调用或产出方案）
              ├─► tools（服务端工具：时间/天气等） ──► chat
              ├─► client_action（端侧只读采集：get_schedule_and_tasks_snapshot / free_slots / search） ──► chat
              ├─► verify_reschedule（拦截 propose_reschedule_plan，执行确定性数学约束校验）
              │      ├─► 校验失败 且 verify_attempts < 2：注入结构化纠错 ToolMessage ──► chat（反思重算）
              │      └─► 校验通过（或达最大重试附告警）：进入批量审批 interrupt ──► chat（输出回执总结）
              └─► END
```

## 2. 核心模块设计

### 2.1 后端确定性日程约束校验器（`backend/app/agent/schedule_verifier.py`）
- **输入**：
  - `snapshot`: 当日/目标区间已有日程列表（`event_id`, `title`, `start_iso`, `end_iso`）
  - `operations`: LLM 提议的重排操作列表（`move_event` / `create_event` / `reschedule_reminder`）
  - `memory_context`: 用户长期偏好列表（解析显式禁排时间窗口，如 `19:00-21:00 健身`、`12:00-13:30 午休`）
- **确定性校验规则**：
  1. **时间合法性**：每条日程操作必须满足可解析 ISO 时间且 `end > start`，时长至少 5 分钟；
  2. **零时间重叠校验**：将未移动的原日程 + 移动后的新时段 + 新增日程投影到同一时间轴并按开始时间排序，检测任意相邻项 `prev.end > curr.start`，输出精确冲突对；
  3. **偏好禁排窗口校验**：从 `memory_context` 提取固定时间窗口（如 `HH:MM-HH:MM` 或 `晚上7点-9点` 等常见中文表达）并检测是否与新排日程冲突；
  4. **引用完整性**：`move_event` 必须引用有效 `event_id`（当快照存在时核对存在性）。
- **输出**：`VerifyReport(passed, conflict_count, preference_violations, issues, checked_event_count, summary_badges)`。

### 2.2 端侧合并快照采集（`get_schedule_and_tasks_snapshot`）
- 单次只读 `interrupt(kind="client_tool_request")` 聚合拉取目标日期区间内的系统日历日程（`event_id`, `title`, `start_iso`, `end_iso`, `location`）以及未完成/逾期的系统提醒事项（`id`, `title`, `due_iso`, `is_overdue`），将原来多次跨端往返合并为 1 次。

### 2.3 事务性批量重排执行器（`app/lib/services/reschedule_executor.dart`）
- 接收用户勾选后的 `List<RescheduleOperation>`；
- 逐项执行前先保存受影响项的 `before` 快照，写入成功后记入 `completedStack`；
- 若某条关键写操作失败（权限拒绝/EventKit 错误/异常），立即按逆序遍历 `completedStack` 执行补偿回滚（已更新日程恢复原起止时间、已新建日程调用 `deleteEvent`、已改提醒恢复原截止时间）；
- 返回 `BatchRescheduleExecutionResult`（含 `succeededCount`、`failedOp`、`rolledBack`、`rollbackErrors`、`itemResults`），作为 `/resume` 的 `result` 回传云端。

### 2.4 可视化 UI 组件
- **`RescheduleDiffCard`**（`app/lib/widgets/reschedule_diff_card.dart`）：
  - 顶部渲染校验报告徽章（绿色 `0 冲突校验通过` 或琥珀色提醒）；
  - 列表渲染每条变更的 Before（删除线灰字）→ After（高亮 Indigo）时间轴卡片 + 原因标签 + 单条勾选开关；
  - 底部提供「批准并一键重排 (N 项)」与「取消」按钮。
- **`PlanStepperWidget`**（`app/lib/widgets/plan_stepper_widget.dart`）：
  - 展示 `List<AgentPlanStep>`，默认折叠为单行当前进度摘要（带脉冲/完成态图标），点击展开展示完整步骤链、端/云执行域徽章与耗时。
- **`DemoScenarioSeeder`**（`app/lib/services/demo_scenario_seeder.dart`）：
  - 所有注入数据标题统一带 `[Demo]` 前缀（或备注含 `[PocketPilot-Demo]`），支持幂等写入与一键精准清理，绝不误删用户真实数据。
