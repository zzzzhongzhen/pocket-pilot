<div align="center">

# PocketPilot

**端云协同隐私记账与截图记忆 Agent（离线截忆 · 隐私账本 · 脱敏预算规划）**

[![Flutter](https://img.shields.io/badge/Flutter-3.x-02569B?logo=flutter&logoColor=white)](https://flutter.dev)
[![Swift](https://img.shields.io/badge/iOS_Native-Swift_Metal-F05138?logo=swift&logoColor=white)](https://developer.apple.com/swift/)
[![llama.cpp](https://img.shields.io/badge/On--Device-llama.cpp_GBNF-6C5CE7)](https://github.com/ggml-org/llama.cpp)
[![FastAPI](https://img.shields.io/badge/FastAPI-0.115-009688?logo=fastapi&logoColor=white)](https://fastapi.tiangolo.com)
[![LangGraph](https://img.shields.io/badge/LangGraph-Agent_Verifier-FF6B35)](https://langchain-ai.github.io/langgraph)

<br />

<img src="docs/assets/pocketpilot-demo.gif" alt="PocketPilot 核心场景演示" width="920" />

</div>

---

## 项目简介

**PocketPilot** 是一个面向高频截图与个人财务隐私场景的 **端云协同 Personal Agent**：
- **「截忆」离线第二大脑**：纯本地 Apple Vision OCR + 512 维 BGE 语义向量索引，自动识别相册里的支付小票、车辆出保、会员续费与攻略截图，卡片直接一键入账、设系统提醒或发给助手；原图永不出手机。
- **隐私记账与长截图批量入账**：支持对话自然语言秒记账（如「今天花了20块钱买菜」直通本地 SQLite）与微信/支付宝账单列表长截图多笔拆解、勾选微调批量入账。
- **端云脱敏预算校验 Agent**：遇到消费与出行规划时，本地脱敏真实存款与卡号为安全预算区间后交由云端 LangGraph 执行；`budget_verifier` 确定性拦截超支并自动打回重算，最终经 `interrupt/resume` 人工审批落地系统日历与提醒事项。

---

## 核心界面一览

<div align="center">
  <img src="docs/assets/pocketpilot-preview.png" alt="PocketPilot 四大核心界面" width="920" />
</div>

---

## 端云协同架构

```mermaid
flowchart LR
    U["用户输入 / 语音 / 截图"] --> R["端侧两级路由器\nL1 硬隐私与脱敏分流 + L2 BGE 语义路由"]

    R -->|"绝对隐私 / 离线 / 单句记账"| L["端侧引擎 (iOS)\nllama.cpp (Metal + GBNF 语法约束)\nVision OCR + bge-small-zh-v1.5"]
    L --> DB[("本地 SQLite\n隐私账本 · 截忆向量 · 私人备忘")]
    L --> EK["iOS EventKit\n系统日历 & 提醒事项"]

    R -->|"脱敏后复杂规划 (L1-redacted / L2-semantic)"| G["隐私脱敏网关\n卡号/金额 → 预算区间\n私密备忘 100% 物理拦截"]
    G -->|"SSE 流式 + Last-Event-ID 续传"| C["云端 LangGraph Agent (FastAPI)"]
    C --> V["budget_verifier\n确定性超支验算 / 自动打回重算"]
    V --> H["Human-in-the-loop\ninterrupt() 人工审批闸门"]
    H -->|"用户确认后 /resume"| EK
```

---

## 核心技术亮点

| 模块 | 实现方案与工程细节 |
|---|---|
| **iOS 真端侧推理** | `llama.cpp` + Metal GPU 加速（`n_gpu_layers=99`），采样链前置 `llama_sampler_init_grammar` (GBNF) 物理锁死工具调用 JSON 根治 1.5B/3B 小模型复读；监听 `didReceiveMemoryWarningNotification` 自动卸载防 Jetsam 闪退 |
| **本地语义路由 & RAG** | 集成 `bge-small-zh-v1.5` 512 维向量与混合检索，支持「截忆」语义秒搜与 L2 口语隐含规划语义路由（`L2-semantic-bge`） |
| **隐私脱敏与可审计** | 区分绝对隐私（密码/身份证/病历 100% 锁端侧）与“财务+规划”混合句（`L1-redacted-cloud` 本地脱敏卡号与金额区间后上云），每条气泡可打开「端云路由透视镜」审计拦截记录 |
| **LangGraph 确定性校验** | 后端 `budget_verifier` 节点对云端规划总开销做硬边界校验，超支自动打回重规划；写系统日历/提醒统一走 `interrupt/resume` 审批与幂等键防重复写入 |
| **长截图多笔账单解析** | 端侧 Vision OCR + `ReceiptOcrParser.parseBatch()`，自动过滤月汇总行与日期连字符误匹配，支持微信/支付宝账单列表多笔拆解与勾选批量入账 |

---

## 30 秒一键演示（开箱即用）

### 1. 启动云端 Agent 后端
```bash
# 首次运行需在 backend/.env 配置 LLM API Key（参考 backend/.env.example）
./scripts/start_demo.sh
```
脚本会自动在 `0.0.0.0:8000` 启动 FastAPI，并打印当前 Mac 局域网 IP 与对应的真机/模拟器启动命令。

### 2. 启动 Flutter App（iOS 模拟器或真机）
```bash
# iOS 模拟器
cd app && flutter run

# iPhone 真机（推荐 Release 模式，体验最佳）
cd app && flutter run --release --dart-define=API_BASE_URL=http://<你的Mac局域网IP>:8000
```

### 3. 高光演示动线（约 30 秒）
1. **一键注入演示数据**：打开右上角「设置」→ 点击 **「加载演示剧本」**（自动写入隔离标记的杭州攻略截忆、模拟账单与偏好记忆，演示完可一键清理不污染真实数据）。
2. **自然语言秒记账**：在「助手」输入框输入 **`今天花了20块钱买菜`** → 端侧直通本地账本，实时反馈本月剩余预算。
3. **截忆离线索引与行动**：切到「截忆」Tab → 查看顶部发现摘要条，点击卡片 **「设为提醒」** 或 **「一键入账」**。
4. **端云脱敏预算校验**：点击首页高光示例或输入 **`结合杭州攻略和我的资金状况，帮我规划不超支的周末出行`** → 观察端云脱敏审计徽章、LangGraph 防超支审批卡片与「路由透视镜」。

---

## 自动化测试与质量保障

```bash
# Flutter 静态分析与端侧全量测试（96 项：含路由 40-Case 评测、GBNF 意图抽取、长截图批量入账、脱敏审计）
cd app && flutter analyze && flutter test

# 后端 LangGraph 与预算校验全量测试（29 项：含超支自动打回重算、SSE 断点续传、interrupt/resume）
cd backend && uv run pytest -v
```

---

## 项目结构与核心文档

```text
pocket-pilot/
├── app/                   # Flutter 跨端 + iOS Swift 原生插件（llama.cpp / Vision OCR / EventKit）
├── backend/               # FastAPI + LangGraph 状态图（budget_verifier / SSE / Checkpointer）
├── scripts/               # 一键演示启动脚本
└── docs/
    ├── assets/            # 演示 GIF 与界面预览图
    ├── 00-产品需求清单PRD.md
    ├── 01-产品与架构设计.md
    └── 踩坑与难点记录.md   # 端侧内存/GBNF/脱敏路由/LangGraph 完整踩坑复盘
```
