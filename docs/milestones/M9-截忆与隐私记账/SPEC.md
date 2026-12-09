# M9 技术规格书（SPEC）：端云协同五大引擎映射

---

## 1. 五大底层技术职责边界
1. **离线 Vision OCR（iOS Native）**：
   - 复用 `NativeActionPlugin.swift` 的 `VNRecognizeTextRequest`，新增 `fetchRecentScreenshots` 通过 `PHAssetCollection`（`.smartAlbumScreenshots`）批量读取最近截图并本地提取文本与缩略图，**原图 0 上传**。
2. **端侧 `llama.cpp`（Metal GPU）**：
   - `ReceiptOcrParser`：正则快速提取金额/时间/商户，端侧 LLM 兜底解析非标小票与地址。
   - `LocalLlmChatEngine`：离线秒查历史消费与截图内容（飞行模式可用）。
3. **BGE 512 维本地向量 RAG**：
   - `LocalShotsStore` 存储截图 OCR 文本与 512 维 `embedding BLOB`（复用 `VectorCodec`），支持余弦相似度 + 关键词混合检索。
4. **端云脱敏路由与透视镜**：
   - `HybridRouter` / `HybridRouterEngine`：查截图、查历史账单走端侧（0 上传）；消费/出行/省钱综合规划走云端，并在本地拦截真实存款、银行卡号、具体商户地址与明细流水，仅上传脱敏预算区间、分类占比与脱敏攻略摘要。
5. **云端 LangGraph 确定性校验与审批**：
   - `backend/app/agent/budget_verifier.py`：纯 Python 确定性财务校验器，验证：
     - 分项金额加总 == 声明总花费；
     - 方案总花费 ≤ 本月剩余可用预算，且不触碰应急金红线；
     - 若含日程安排，同步校验时间无冲突。
   - 校验失败自动打回云端 LLM 反思重算（最多 2 轮），通过后经 `interrupt()` 下发 `BudgetActionPlan` 审批卡，用户勾选后在本地落地（记账预算预留 / 写入 EventKit 提醒或日历 / 更新分类预算）。

---

## 2. 核心本地数据模型
- **`LedgerEntry`**：`id`, `type` (`expense` / `income`), `amount`, `merchant`, `category`, `occurredAt`, `address`, `note`, `screenshotId`, `source` (`camera` / `screenshot` / `manual`), `isDemo`。
- **`FinancialProfile`**：`monthlyBudget`, `availableSavings`, `fixedMonthlyExpense`, `savingsGoal`, `categoryBudgets`（Map）。
- **`ShotMemory`**：`id`, `assetId`, `imagePath`, `ocrText`, `summary`, `category`, `tags`, `capturedAt`, `linkedLedgerId`, `embedding`, `isDemo`。
