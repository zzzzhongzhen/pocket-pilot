<div align="center">

# PocketPilot

**端云协同多模态个人行动与记忆 Agent（拍照/多图关联拆解 · 杂乱截图 AI 归纳 · 隐私账本）**

[![Flutter](https://img.shields.io/badge/Flutter-3.x-02569B?logo=flutter&logoColor=white)](https://flutter.dev)
[![Swift](https://img.shields.io/badge/iOS_Native-Swift_Metal-F05138?logo=swift&logoColor=white)](https://developer.apple.com/swift/)
[![llama.cpp](https://img.shields.io/badge/On--Device-llama.cpp_GBNF-6C5CE7)](https://github.com/ggml-org/llama.cpp)
[![FastAPI](https://img.shields.io/badge/FastAPI-0.115-009688?logo=fastapi&logoColor=white)](https://fastapi.tiangolo.com)
[![LangGraph](https://img.shields.io/badge/LangGraph-Agent_Verifier-FF6B35)](https://langchain-ai.github.io/langgraph)

<br />

<img src="docs/assets/pocketpilot-demo.gif" alt="PocketPilot 最新 M10 核心场景演示" width="920" />

</div>

---

## 项目简介

**PocketPilot** 是一个围绕 **“多模态随手收集 → AI 结构化落库 + 杂乱截图模糊检索归纳”** 打造的端云协同 Personal Agent，采用 Google App 纯白极简 3-Tab 架构（**助手 / 记忆库 / 清单**）：
- **多模态统一输入与四合一可编辑草稿**：在「助手」点 `+` 号可**拍照直发 AI 理解**，或一次**相册多选最多 5 张图**先预览缩略图再发（发出的图片直接展示在对话气泡内，点开可缩放）；AI 自动判断多图是**关联合并**（如高铁+酒店串联）还是**各自独立**，并弹出可现场编辑的 **记账 / 日历 / 提醒 / 备忘** 四合一草稿卡，确认即落库。
- **杂乱信息模糊检索与跨图 AI 归纳**：在「记忆库」聚合离线截图与私人备忘，基于 Apple Vision OCR 版面同行清洗 + 512 维 BGE 语义检索，一键 **「AI 归纳」** 输出去重总结并标注 `[截图#N]` 出处。
- **端云协同与隐私脱敏**：绝对隐私（密码/身份证/病历/私人备忘）100% 锁死手机本地；财务规划混合句本地脱敏卡号与金额为预算区间后上云；断网时由端侧 `llama.cpp`（Metal + GBNF 语法约束）兜底执行。

---

## 核心界面一览

<div align="center">
  <img src="docs/assets/pocketpilot-preview.png" alt="PocketPilot 四大核心界面" width="920" />
</div>

---

## 端云协同架构

```mermaid
flowchart LR
    U["文本 / 语音直发 / +号拍照 / 多图(≤5)"] --> OCR["iOS Vision OCR\n版面同行合并 + 导航噪声清洗\n360px 持久化缩略图（原图不出端）"]
    OCR --> R["两级端云路由与多模态分流\nL1 硬隐私与脱敏分流 + L2 BGE 语义路由"]

    R -->|"绝对隐私 / 离线 / 单句记账"| L["端侧引擎 (iOS)\nllama.cpp (Metal + GBNF 语法约束)\nbge-small-zh-v1.5 512维向量"]
    L --> DB[("本地 SQLite\n记忆库(截图+备忘) · 账本")]
    L --> EK["iOS EventKit\n系统日历 & 提醒事项"]

    R -->|"脱敏多图关联 / 跨图归纳 / 复杂规划"| G["隐私脱敏网关\n卡号/金额 → 预算区间\n私密备忘 100% 物理拦截"]
    G -->|"REST / SSE (仅脱敏纯文本)"| C["FastAPI + LangGraph 云端引擎\n/ingest/analyze · /shots/summarize · budget_verifier"]
    C -->|"四合一可编辑草稿卡 / 人工审批"| EK
```

---

## 核心技术亮点

| 模块 | 实现方案与工程细节 |
|---|---|
| **多图关联与四合一草稿** | 原生 `PHPicker` 多选（≤5 张）+ 相机拍照直发 + 气泡图片网格展示；后端 `/api/v1/ingest/analyze` 结合日期/实体交集判定 `merged / separate`，前端 `UnifiedActionDraftCard` 支持四类切换与现场编辑后一次性落库 |
| **OCR 版面清洗与跨图归纳** | Apple Vision 利用 `boundingBox` 合并同行左右栏并过滤 `< / ×` 等导航噪声；「记忆库」支持 BGE 512 维语义搜 + `/api/v1/shots/summarize` 跨图去重归纳并附带 `[截图#N]` 引用 |
| **iOS 真端侧推理（GBNF）** | `llama.cpp` + Metal GPU 加速（`n_gpu_layers=99`），采样链最前端挂载 `llama_sampler_init_grammar` 物理锁死工具调用 JSON 根治 1.5B/3B 小模型复读；监听系统内存警告自动卸载防 Jetsam 闪退 |
| **两级脱敏路由与透明审计** | L1 区分绝对隐私（100% 锁端侧）与“财务+规划”混合句（`L1-redacted-cloud` 本地脱敏卡号与金额区间后上云），L2 结合 `bge-small-zh-v1.5` 语义路由，每条气泡可点开「路由透视镜」审计拦截记录 |
| **LangGraph 校验与长截图记账** | 云端 `budget_verifier` 超支自动打回重算 + `interrupt/resume` 审批；端侧 `ReceiptOcrParser.parseBatch()` 过滤月汇总行与日期干扰，支持微信/支付宝账单长截图多笔勾选入账 |

---

## 30 秒一键演示（开箱即用）

### 1. 启动云端 Agent 后端
```bash
# 首次运行需在 backend/.env 配置 LLM API Key（参考 backend/.env.example）
./scripts/start_demo.sh
```

### 2. 启动 Flutter App（iOS 模拟器或真机）
```bash
# iOS 模拟器
cd app && flutter run

# iPhone 真机（推荐 Release 模式，支持原生相机拍照与完整 Metal 端侧加速）
cd app && flutter run --release --dart-define=API_BASE_URL=http://<你的Mac局域网IP>:8000
```

### 3. 高光演示动线（约 30 秒）
1. **多图关联 + 四合一可编辑草稿**：在「助手」点左下角 **`+`** → 选「从相册选图（支持多张）」挑 2 张相关图（如高铁+酒店）→ 缩略图预览后点发送 → 观察用户气泡展示图片 + AI 合并拆解出可编辑草稿卡，改金额后点「确认添加」。
2. **拍照直发 & 语音直发**：点 **`+`** →「拍照识别」拍小票/备忘，确认后直接走 AI 理解；点麦克风说一句待办/消费，确认后自动直发。
3. **杂乱截图跨图 AI 归纳**：切到 **「记忆库」** Tab → 模糊搜索或直接点 **「AI 归纳」** 查看带 `[截图#N]` 引用的总结结论。
4. **统一清单核对**：切到 **「清单」** Tab → 切换「账本 / 日程与提醒」查看刚才一键落地的所有结构化记录。

---

## 自动化测试与质量保障

```bash
# Flutter 静态分析与端侧全量测试（99 项：含多图关联、四合一草稿、气泡图、跨图归纳、GBNF、路由评测）
cd app && flutter analyze && flutter test

# 后端全量测试（33 项：含 /ingest/analyze 多图合并与独立、/shots/summarize、LangGraph 预算校验与审批）
cd backend && uv run pytest -v
```

---

## 项目结构与核心文档

```text
pocket-pilot/
├── app/                   # Flutter 3-Tab UI + iOS Swift 原生插件（llama.cpp GBNF / Vision OCR / Camera / EventKit）
├── backend/               # FastAPI + LangGraph（/ingest/analyze · /shots/summarize · budget_verifier · SSE）
├── scripts/start_demo.sh  # 一键启动后端并输出局域网真机/模拟器运行命令
└── docs/
    ├── assets/            # 5 幕演示 GIF 与四屏界面预览图
    ├── 00-产品需求清单PRD.md
    ├── 01-产品与架构设计.md
    └── 踩坑与难点记录.md   # M1–M10 全阶段 4 段式排障与架构权衡账本
```
