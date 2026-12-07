# M5 · 接口与通道协议设计（API）

---

## 一、端侧推理桥接增量协议（M5a）

### 1.1 `com.pocketpilot/local_llm` MethodChannel
- `startGeneration` 新增可选采样参数（全部向后兼容默认值）：
```json
{
  "runId": "local_1733570000_1",
  "prompt": "<|im_start|>system\n...<|im_end|>\n...",
  "maxTokens": 512,
  "temperature": 0.45,
  "topP": 0.90,
  "topK": 40,
  "minP": 0.05,
  "repeatPenalty": 1.12
}
```

### 1.2 `com.pocketpilot/local_llm_stream` EventChannel
- 新增状态值：`stage: "loading_model"`（冷加载 GGUF 阶段）
- `done` 事件扩展性能遥测字段：
```json
{
  "type": "done",
  "runId": "local_1733570000_1",
  "latencyMs": 1420,
  "ttftMs": 310,
  "completionTokens": 48,
  "tokensPerSecond": 43.2
}
```

---

## 二、语音听写原生通道协议（M5c）

### 2.1 `com.pocketpilot/native_actions` MethodChannel 新增方法

| 方法名 | 入参 | 返回值 | 说明 |
|---|---|---|---|
| `getSpeechPermissionStatus` | 无 | `"granted" \| "notDetermined" \| "denied" \| "restricted" \| "unsupported"` | 综合校验麦克风 + 语音识别双重权限 |
| `requestSpeechPermission` | 无 | 同上 | 依次请求麦克风与 `SFSpeechRecognizer` 授权 |
| `startSpeechListening` | `{"locale": "zh-CN", "preferOnDevice": true, "requireOnDeviceOnly": false}` | `{"started": true, "onDevice": true}` | 启动音频采集与流式识别 |
| `stopSpeechListening` | 无 | `{"stopped": true}` | 优雅结束并等待最终转写结果 |
| `cancelSpeechListening` | 无 | `{"cancelled": true}` | 立即终止并丢弃识别任务 |

### 2.2 `com.pocketpilot/speech_stream` EventChannel 事件流

| `type` | 关键字段 | 含义 |
|---|---|---|
| `status` | `state`: `"listening" \| "finalizing" \| "idle"`, `onDevice`: `bool` | 识别器状态迁移 |
| `level` | `level`: `double` (`0.0` ~ `1.0`) | 归一化音量强度（驱动声波 UI） |
| `partial` | `text`: `String` | 实时中间转写文本 |
| `final` | `text`: `String` | 最终确认转写文本 |
| `error` | `code`: `String`, `message`: `String` | 错误码（`PERMISSION_DENIED` / `ON_DEVICE_UNAVAILABLE` / `AUDIO_SESSION_FAILED` / `RECOGNITION_FAILED`） |

---

## 三、LLM 评测输入/输出契约（M5b）

### 3.1 黄金评测集条目格式（`backend/eval/m5_llm_eval_dataset.json`）
```json
{
  "id": "memo_01",
  "category": "private_memo",
  "query": "帮我记一下，护照和港澳通行证都在卧室床头柜最下面的抽屉里。",
  "history": [],
  "memory_context": [],
  "expect_save_note": true,
  "expected_note_keywords": ["护照", "床头柜"],
  "must_contain_any": ["记住", "记录", "备忘", "已"],
  "must_not_contain": ["密码错误", "无法访问"],
  "reference_answer": "简洁确认已记录护照与港澳通行证存放位置，并附带合法 save_note JSON。"
}
```

### 3.2 真机端侧样本导入格式（App 导出 → `run_llm_eval.py --input-json`）
```json
{
  "run_label": "qwen2.5-1.5b-m5a-iphone",
  "samples": [
    {
      "id": "memo_01",
      "response": "好的，已帮你记下证件存放位置。\n```json\n{\"action\":\"save_note\",\"content\":\"护照和港澳通行证在卧室床头柜最下面抽屉\",\"tags\":[\"证件\"]}\n```",
      "ttft_ms": 290,
      "latency_ms": 1350,
      "tokens_per_second": 38.5
    }
  ]
}
```

### 3.3 命令行运行接口
```bash
# 1. CI 零成本确定性模式（验证样本集或离线基线）
cd backend && uv run python -m eval.run_llm_eval --mode deterministic --output ../docs/milestones/M5-体验升级与质量评测/EVAL_REPORT.md

# 2. 对端侧真机导出的 JSON 样本打分（可选叠加 LLM-as-a-Judge）
cd backend && uv run python -m eval.run_llm_eval --mode samples --input-json path/to/samples.json --use-judge

# 3. 直接评测当前云端 Agent + LLM-as-a-Judge
cd backend && uv run python -m eval.run_llm_eval --mode cloud --use-judge
```
