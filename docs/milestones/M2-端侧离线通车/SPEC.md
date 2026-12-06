# M2 · 端侧离线通车 — 技术规格与架构设计（SPEC）

> 对应 PRD：[PRD.md](./PRD.md) ｜ 对应通道与存储契约：[API.md](./API.md)

---

## 一、跨端演进架构（无缝挂载到 M1 的 `ChatEngine`）

```mermaid
flowchart TD
    UI["HomeChatPage + SettingsPage + NotesPage"] --> Providers["Riverpod 状态层\nchatProvider / settingsProvider / modelManagerProvider / notesProvider"]
    Providers -->|"依赖倒置 (M1 零重构)"| Engine["ChatEngine 统一接口"]
    Engine -->|"mode == cloud"| Cloud["SseChatClient (M1 已有)"]
    Engine -->|"mode == localOnly"| Local["LocalLlmChatEngine (M2 新增)"]

    Local --> Bridge["LocalLlmBridge 接口\n(隔离原生通道与单元测试 Mock)"]
    Bridge --> Channel["MethodChannel + EventChannel\n(com.pocketpilot/local_llm*)"]
    Channel --> NativeIOS["iOS Swift 插件\n(engineBridge.pluginRegistry + 后台队列 + didReceiveMemoryWarning)"]
    Channel --> NativeAndroid["Android Kotlin 插件\n(后台协程 + onTrimMemory)"]

    Providers --> Download["ModelDownloadService\n(流式写 .part + 原子重命名 + 取消)"]
    Providers --> DB["LocalNotesStore\n(sqflite 本地 SQLite，绝不出端)"]
```

---

## 二、核心技术选型与权衡（Trade-offs）

### 1. 端侧推理集成方式：自写原生 Swift/Kotlin 插件 + `llama.cpp` XCFramework（ADR-4B）
- **选型**：定义 Dart 层 `LocalLlmBridge` 抽象接口，默认通过 `MethodChannel`（控制指令：加载/卸载/停止）+ `EventChannel`（token 流）对接**自写 Swift（iOS）与 Kotlin（Android）原生插件**，底层链接 `llama.cpp` 预编译 XCFramework / JNI。
- **为什么选择全手写原生插件而非第三方黑盒 Flutter 插件？**
  1. 彻底掌控 **iOS 内存警告（`didReceiveMemoryWarning`）防 Jetsam 强杀** 与 **后台线程推理 + 主线程回调（`DispatchQueue.main.async`）**；
  2. 严格遵循 Flutter 3.50+ 规范，通过 `engineBridge.pluginRegistry` 注册 iOS 原生插件；
  3. 抽出 `LocalLlmBridge` 后，在 iOS 模拟器（无 Metal 加速）和 CI 单测里可以一键注入 `FakeLocalLlmBridge`，开发与自动化测试完全不卡壳。

### 2. 模型文件下载与存储可靠性
- **存放位置**：`getApplicationSupportDirectory()/models/`（非临时缓存目录，不会被系统随时清理；iOS 端需设置 `isExcludedFromBackup = true`，避免 1GB 模型撑爆用户 iCloud 备份）。
- **防半残文件损坏**：下载先写入 `<model>.gguf.part`，校验大小（与可选 SHA256）通过后再原子重命名为 `<model>.gguf`；用户取消时立即关闭流并清理 `.part`。

### 3. 本地隐私备忘存储选型：`sqflite`
- **为什么不用 `SharedPreferences`？** `SharedPreferences` 只适合存轻量开关（如端云模式），不适合存大量隐私备忘、关键词搜索，也无法平滑升级 M4 的 SQLite FTS5 / 向量检索。
- **表设计**：`private_notes(id, content, tags, created_at, updated_at)`，完全保存在 App 本地沙盒。

### 4. M1 → M2 的零重构衔接点
- 只需修改 `chatEngineProvider`：监听 `settingsProvider` 的 `inferenceMode`：
  - `cloud` → 返回 `SseChatClient`；
  - `localOnly` → 返回 `LocalLlmChatEngine`。
- `ChatNotifier` 与 `HomeChatPage` **无需任何结构性改动**，只需把 `DoneEvent(source: 'local', ...)` 正常吐给现有状态机，气泡底部自动渲染 `本地离线 · X.Xs`。

---

## 三、M2 分层排障地图（出问题先从哪查？）

当端侧离线对话出现异常时，按以下 4 层自底向上排查（每层 30 秒定位边界）：

| 故障现象 | 优先排查层级 | 第一现场检查动作 |
|---|---|---|
| 下载卡住 / 校验失败 / 重启后模型消失 | **存储与下载层** (`ModelDownloadService`) | 检查沙盒路径是否存在 `.part` 残留、磁盘剩余空间、HTTP 状态码与 `Content-Length` |
| 发消息报 `MissingPluginException` | **原生注册层** (`AppDelegate` / `MainActivity`) | 检查 Flutter 3.50+ 是否通过 `engineBridge.pluginRegistry` 注册了同名 Channel，是否冷重启（热重载不生效原生代码） |
| 推理中途 App 闪退无 Dart 堆栈 | **原生内存层** (iOS Jetsam / OOM) | 检查 Xcode Console 是否有 `didReceiveMemoryWarning` / Jetsam 日志；确认上下文窗口 `n_ctx` 与量化位数（优先 Q4_K_M、1.5B） |
| 吐字卡死 UI 或无响应 | **线程与流层** (`EventChannel` / `Stream`) | 确认推理在后台线程跑、调 `eventSink` 前是否切回主线程（`DispatchQueue.main.async`），以及 `stop` 是否取消了订阅 |
