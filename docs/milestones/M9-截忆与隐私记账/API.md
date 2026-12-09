# M9 接口与通信协议设计（API.md）

---

## 1. Flutter ↔ iOS Native MethodChannel (`pocketpilot/native_actions`)
### `fetchRecentScreenshots`
- **Request**: `{ "limit": 20, "sinceEpochMs": 1733000000000 }`
- **Response**:
  ```json
  {
    "granted": true,
    "items": [
      {
        "assetId": "LOCAL-UUID/L0/001",
        "capturedAtMs": 1733740800000,
        "thumbnailPath": "/tmp/shot_xxx.jpg",
        "ocrText": "星巴克咖啡(静安寺店)\n2026-12-09 14:22\n实付 ¥38.00",
        "width": 1179,
        "height": 2556
      }
    ]
  }
  ```

---

## 2. Cloud Agent Client-Side Tools (`backend/app/tools/client_tools.py`)
### `get_sanitized_financial_and_shots_context`
- **用途**：拉取本地脱敏后的资金预算区间与相关截图摘要（禁止包含真实存款、卡号、具体住址或完整流水）。
- **Payload 示例**：
  ```json
  {
    "budget_tier": "remaining_1000_to_2000",
    "remaining_budget_cny": 1520.0,
    "savings_goal_cny": 2000.0,
    "top_expense_ratios": {"餐饮": 0.42, "交通": 0.18, "娱乐": 0.25},
    "sanitized_shots": [
      {"title": "周末周边游攻略截图", "estimated_cost": 980.0, "tags": ["出行", "咖啡"]}
    ]
  }
  ```

### `propose_budget_action_plan`
- **用途**：提交经过 `budget_verifier` 校验的消费/出行/预算调整方案，触发 LangGraph `interrupt()` 人工审批。
- **Payload**:
  ```json
  {
    "title": "周末杭州低预算轻出行方案",
    "total_cost": 980.0,
    "remaining_after": 540.0,
    "items": [
      {"name": "高铁往返", "category": "交通", "cost": 146.0},
      {"name": "民宿1晚", "category": "出行", "cost": 480.0},
      {"name": "餐饮咖啡", "category": "餐饮", "cost": 354.0}
    ],
    "actions": [
      {"kind": "create_reminder", "title": "周六出发前核对车票", "dueIso": "2026-12-12T08:00:00"},
      {"kind": "reserve_budget", "category": "出行", "amount": 980.0}
    ],
    "verification": {
      "passed": true,
      "checks": ["分项加总一致 (¥980)", "不超本月剩余预算 (余 ¥540)", "未触碰应急储蓄红线"]
    }
  }
  ```
