# M6 · 接口与原生通道协议设计（API）

---

## 一、iOS 提醒事项原生通道协议（M6b）

复用 `com.pocketpilot/native_actions` MethodChannel：

| 方法名 | 入参 | 返回值 | 说明 |
|---|---|---|---|
| `getReminderPermissionStatus` | 无 | `"granted" \| "notDetermined" \| "denied" \| "restricted" \| "unsupported"` | 查询 iOS Reminders 权限 |
| `requestReminderPermission` | 无 | 同上 | 请求完整提醒事项访问权限 |
| `listReminders` | `{"includeCompleted": false}` | `List<Map>` (`id, title, dueIso, isCompleted, notes, listTitle`) | 拉取未完成/近期提醒 |
| `createReminder` | `{"title": String, "dueIso": String?, "notes": String?}` | 单个 Reminder Map | 写入 iOS 系统提醒事项 |
| `completeReminder` | `{"id": String, "completed": bool}` | `{"updated": true}` | 勾选完成或取消完成 |
| `snoozeReminder` | `{"id": String, "dueIso": String}` | 单个 Reminder Map | 一键顺延提醒截止时间 |
| `deleteReminder` | `{"id": String}` | `{"deleted": true}` | 删除提醒事项 |

---

## 二、深链与 AppIntents 通道协议（M6b）

- **URL Scheme**：`pocketpilot://`
  - `pocketpilot://voice` → 打开首页并立即启动语音听写
  - `pocketpilot://brief` → 打开首页并触发今日排雷简报
  - `pocketpilot://capture?text=<URL编码文本>` → 打开首页并自动执行多意图复合拆解
- **MethodChannel / EventChannel**：
  - `com.pocketpilot/native_actions` → `consumeInitialDeepLink()` 返回冷启动时暂存的 URL（单次消费后清空）
  - `com.pocketpilot/deep_link_stream` → 热启动/切回时推送深链 URL 字符串

---

## 三、云端新增客户端工具与多意图协议（M6b / M6c）

### 3.1 `search_calendar_events`（只读本地检索，自动静默回传）
- 服务端 `action_required` (`kind="client_tool_request"`):
```json
{
  "tool": "search_calendar_events",
  "args": {"query": "产品评审", "start_date": "2026-12-08", "end_date": "2026-12-14"}
}
```
- 客户端 `/resume` 回传（`CalendarSearchToolResult`）：
```json
{
  "matches": [
    {
      "event_id": "EK_123",
      "title": "产品评审",
      "start_iso": "2026-12-08T15:00:00",
      "end_iso": "2026-12-08T16:00:00",
      "location": "A座302"
    }
  ]
}
```

### 3.2 `create_reminder`（系统提醒事项写入，走确认审批卡）
- 服务端 `action_required` (`kind="approval"`, `risk_level="medium"`):
```json
{
  "tool": "create_reminder",
  "args": {"title": "带合同出门", "due_iso": "2026-12-10T18:30:00", "notes": "约老张吃饭前准备"}
}
```

### 3.3 多意图组合指令块（`multi_action`，气泡内隐藏原 JSON、渲染组合落地卡）
```json
{
  "action": "multi_action",
  "summary": "已为你拆解出 1 个日程、1 条提前提醒与 1 条长期记忆",
  "calendar_events": [
    {"title": "和老张吃饭", "start_iso": "2026-12-10T19:00:00", "end_iso": "2026-12-10T20:30:00", "location": "南山"}
  ],
  "reminders": [
    {"title": "提前出发带合同", "due_iso": "2026-12-10T18:30:00", "notes": "约老张吃饭"}
  ],
  "memories": [
    {"category": "contact", "content": "老张喜欢喝美式咖啡", "is_private": false}
  ]
}
```
