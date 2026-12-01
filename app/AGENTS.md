# PocketPilot App · Flutter / Dart / iOS 原生桥接编码规范

> 本文件仅对 `app/` 目录生效，与根目录 `AGENTS.md` 叠加。

## 1. 架构与状态管理
- 状态管理统一使用 **Riverpod**，UI Widget 保持纯净，不直接发 HTTP 请求或写复杂业务逻辑。
- 目录分层建议：`lib/models/`（不可变实体与密封类）、`lib/services/`（SSE 客户端、端侧模型抽象、日历桥接、路由器）、`lib/providers/`（Riverpod 状态）、`lib/pages/`（3 个核心页面）、`lib/widgets/`（复用卡片组件）、`lib/storage/`（本地 SQLite）。

## 2. 流式与资源生命周期铁律
- 所有 `StreamSubscription`、`StreamController`、`http.Client`、`TextEditingController` 必须在 `dispose` / `ref.onDispose` 中显式释放，防止内存泄漏与后台悬空连接。
- SSE 字节流必须按 UTF-8 流式解码并做行缓冲（处理半包/粘包与多字节中文跨 chunk 截断），禁止直接把单个 raw chunk 当完整一行解析。
- 耗时解析或本地推理严禁阻塞主 UI Isolate（必须放后台 Isolate 或原生后台线程）。

## 3. iOS / Android 原生桥接规范
- 本项目基于 Flutter 3.50+（`UIScene` / `FlutterImplicitEngineDelegate` 架构）：iOS 自定义插件必须通过 `engineBridge.pluginRegistry` 注册，**不要**依赖旧版 `window?.rootViewController as? FlutterViewController`。
- `EventChannel` 推送 token 流时，推理在后台线程执行，调用 `eventSink` 必须切回主线程（`DispatchQueue.main.async`）。
- 端侧大模型必须监听 iOS 内存警告（`didReceiveMemoryWarning`）及时释放 KV Cache / 模型实例，防止触发 Jetsam 强杀。
- 任何系统权限（日历、提醒、相册、语音）必须在 `Info.plist` / `AndroidManifest.xml` 声明，并在拒权时优雅引导而非崩溃。

## 4. 验证要求
- 每次改动后运行 `flutter analyze` 确保零 error，并执行 `flutter test` 验证核心解析与路由单测通过。
