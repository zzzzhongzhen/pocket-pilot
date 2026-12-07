# M5 · 技术规格与模块设计（SPEC）

---

## 一、M5a · 端侧离线引擎重构

### 1.1 iOS 原生 `LocalLlmPlugin.swift` 关键改造
1. **KV Cache 隔离与上下文裁剪**：
   - 在 `LlamaRuntimeBackend.generate()` 执行 `llama_decode` 前调用 `llama_memory_clear(llama_get_memory(context), true)`，消除跨轮次 KV 状态污染。
   - 当 `tokens.count > maxPromptBudget`（`nCtx - maxTokens - 32`）时，优先保留头部 system 指令与尾部最新 user 指令，防止超窗触发 `DECODE_FAILED`。
2. **完整采样器链（适配 Qwen2.5 1.5B/3B Q4_K_M）**：
   - `llama_sampler_init_penalties(64, repeatPenalty, 0.0, 0.0)`（默认 `repeatPenalty = 1.12`）
   - `llama_sampler_init_top_k(40)`
   - `llama_sampler_init_top_p(0.90, 1)`
   - `llama_sampler_init_min_p(0.05, 1)`
   - `llama_sampler_init_temp(temperature)`（默认 `0.45`，可通过 Dart 参数覆盖）
   - `llama_sampler_init_dist(seed)`
3. **Byte-Level UTF-8 流式解码器（`Utf8StreamAssembler`）**：
   - 维护 `pendingBytes: [UInt8]`；每次 `llama_token_to_piece` 返回原始字节后追加进缓冲区，计算最长合法 UTF-8 前缀（检查末尾 1–3 字节是否为未闭合多字节前缀 `0xC0..0xF7` 起始序列），只 flush 完整字符并保留残余字节到下一 token。
   - 生成结束时统一 flush 残留缓冲。
4. **性能遥测与冷加载阶段**：
   - `loadModel` 前/中若未加载则发射 `status: loading_model`；
   - `generate` 记录 `promptDoneAt` 与首个可见字符的 `firstTokenAt`，在 `done` 事件中返回 `latencyMs`、`ttftMs`、`completionTokens`、`tokensPerSecond`。

### 1.2 Dart 侧多轮上下文与 `localOnly` RAG 闭环
- 新增轻量值对象 `ChatHistoryTurn(role: 'user' | 'assistant', content: String)`（定义于 `chat_engine.dart`），`ChatEngine.sendMessage` 增加可选参数 `List<ChatHistoryTurn> history = const []` 与 `DateTime? now`。
- 新增纯函数工具 `LocalPromptBuilder`（便于单测与端侧/评测共享）：
  - 注入当前本地时间（`YYYY-MM-DD 周X HH:mm`）；
  - 仅保留最近 3 轮（最多 6 条 turn）且对每条 assistant 历史截断至 240 字，总历史字符预算 ≤ 900 字，为 `nCtx=2048` 留足生成空间；
  - 输出标准 Qwen ChatML 格式（`<|im_start|>system ...` / `user` / `assistant`）。
- 同步纯 Dart `Utf8ByteStreamDecoder`（在 Dart 层也可验证与复现相同算法），同时 iOS Swift 侧实现同构 `Utf8StreamAssembler`。
- 修复 `chatEngineProvider`：`InferenceMode.localOnly` 同样经由 `HybridRouterEngine`（透传 `forceLocal: true`），执行本地离线 RAG（含私人备忘 + 长期记忆 + BGE 向量缓存），但硬锁目标为 `localEngine`、绝不触碰网络。

---

## 二、M5b · 大模型交互输出质量评测体系

### 2.1 目录与模块分层
```text
backend/eval/
├── __init__.py
├── m5_llm_eval_dataset.json   # 30 题黄金评测集（6 大场景 + 多轮上下文）
├── metrics.py                 # Layer 1 确定性硬指标引擎
├── judge.py                   # Layer 2 LLM-as-a-Judge 4 维度 1-5 分裁判
└── run_llm_eval.py            # CLI 入口：支持确定性CI/云端实测/端侧JSON导入/A-B对比
```

### 2.2 确定性指标公式（Layer 1）
- **JSON 结构合规率**：提取 ` ```json ... ``` ` 代码块并验证 `action == "save_note"` 与非空 `content`。
- **备忘意图 Precision / Recall / F1**：对比用例 `expect_save_note`（true/false）与实际提取结果。
- **3-gram 重复率（`repetition_ratio`）**：对去空白中文文本取滑动 3-gram，`1 - unique_3grams / total_3grams`；超过 `0.35` 判为复读退化。
- **残缺/乱码字符率（`garbled_rate`）**：检测 Unicode 替换符 `\uFFFD`、连续孤立控制字符或截断尾字节特征。
- **零幻觉与关键词命中**：对 `must_contain_any` / `must_not_contain` 规则做严格断言。

### 2.3 LLM-as-a-Judge 评分规范（Layer 2）
- 复用 `backend/.env` 中 `OPENAI_API_KEY` / `OPENAI_BASE_URL` / `OPENAI_MODEL`（通过 `langchain_openai.ChatOpenAI` JSON 结构化输出），输出：
  - `relevance` (1–5)
  - `faithfulness` (1–5)
  - `actionability` (1–5)
  - `conciseness` (1–5)
  - `rationale` (一句中文扣分/加分理由)
- 无 Key 或传入 `--offline-only` 时自动跳过远程 Judge，仅输出 Layer 1 + Layer 3 指标，确保 CI 100% 稳定可运行。

### 2.4 App 内置轻量端侧基准自检
- 新增 `app/lib/services/local_quality_benchmark.dart`：内置 6 道精选中文代表题（含多轮与隐私备忘），依次调用当前已下载的本地端侧模型（支持 `localOnly` 离线跑），计算：
  - 平均 TTFT、平均 `tok/s`、JSON 合规率、3-gram 重复率、乱码率；
  - 生成标准 JSON 负载可一键复制到剪贴板，直接喂给 `backend/eval/run_llm_eval.py --input-json <file>` 做 LLM-as-a-Judge 深度评分。

---

## 三、M5c · iOS 原生语音输入（SFSpeechRecognizer）

- **原生层（`NativeActionPlugin.swift`）**：
  - 复用 `com.pocketpilot/native_actions` 处理权限与启停命令；
  - 新增 `FlutterEventChannel`：`com.pocketpilot/speech_stream` 推送实时语音事件；
  - 音频管线：`AVAudioSession(.record, mode: .measurement)` → `AVAudioEngine.inputNode.installTap` → `SFSpeechAudioBufferRecognitionRequest` → `SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))`；
  - 音量计算：从 `AVAudioPCMBuffer` 计算 RMS 分贝并归一化到 `0.0–1.0`（节流 ~15Hz 推送给 Flutter 驱动声波动画）；
  - 隐私约束：当 `preferOnDevice == true` 且 `recognizer.supportsOnDeviceRecognition` 时开启 `request.requiresOnDeviceRecognition = true`；若 `requireOnDeviceOnly == true` 且设备不支持离线语音，则直接返回明确错误码 `ON_DEVICE_UNAVAILABLE`，绝不静默发往 Apple 服务器。
- **Dart 抽象层（`app/lib/services/speech_repository.dart`）**：
  - `abstract class SpeechRepository` + `MethodChannelSpeechRepository` + `FakeSpeechRepository`；
  - `speechProvider` 管理权限状态（`granted / notDetermined / denied / restricted / unsupported`）与录制状态机（`idle / listening / finalizing / error`）。

---

## 四、M5d · UI 界面与交互升级

- **主题系统（`app/lib/theme/app_theme.dart`）**：
  - `AppTheme.light()` 与 `AppTheme.dark()`，在 `MaterialApp` 中设置 `theme`、`darkTheme`、`themeMode: ThemeMode.system`；
  - 清爽极简色板：主色 Indigo (`#4F46E5`)、浅灰画布 (`#F6F7FB`)、纯白卡片 + `1px` 极淡描边 (`#E5E7EB`)；深色画布 (`#0F1117`) + 深灰卡片 (`#181B24`)。
- **轻量 Markdown 渲染（`app/lib/widgets/markdown_message_text.dart`）**：
  - 零第三方包，安全解析标题（`# / ## / ###`）、有序/无序列表（`- / * / 1.`）、代码块（` ``` `）、行内加粗（`**text**`）与行内代码（`` `code` ``），渲染为 `SelectableText` / 清晰层级组件。
- **HomeChatPage 交互重构**：
  - 顶部栏：精简标题 + 可点击模式切换胶囊（点击弹出 BottomSheet 切 `智能协同 / 优先云端 / 仅本地隐私`）；
  - 空状态：居中品牌标识 + 2x2 快捷场景卡片（点击直接触发对应动作或填充提示）；
  - 底部胶囊输入栏：选图、自适应多行输入、语音听写（录制中展开实时波形条与取消/完成按钮）、发送/停止按钮；
  - 气泡细节：长按复制、优化后的来源标签（附带 `tok/s`）、模型冷加载进度提示。
