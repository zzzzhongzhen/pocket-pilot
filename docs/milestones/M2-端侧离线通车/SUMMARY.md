# M2 · 端侧离线通车 — 阶段复盘与架构总结（SUMMARY）

> 对应文档：[PRD.md](./PRD.md) ｜ [SPEC.md](./SPEC.md) ｜ [API.md](./API.md) ｜ [踩坑与难点记录.md](../../踩坑与难点记录.md)
> 阶段状态：**核心闭环已完成并真机编译通车**（2026-12-06）

---

## 一、M2 四项核心产品与技术决策（ADR）

| 编号 | 维度 | 最终拍板方案 | 为什么这么选（Trade-off） |
|---|---|---|---|
| **ADR-1A** | 产品 / 隐私 | 未下载模型时允许切「仅本地隐私模式」，发消息时在对话流弹下载引导卡，**绝不静默回退云端** | 守住隐私承诺，用户选择离线就绝不偷发网络请求 |
| **ADR-2A** | 产品 / 交互 | 私人备忘双入口：对话里端侧模型抽 `save_note` JSON 弹确认卡 + 备忘页手动增删查 | 兼顾“随口即落地”的端侧结构化能力与 1.5B 小模型偶尔抽不准时的兜底 |
| **ADR-3A** | 技术 / 内存 | 内置 `Qwen2.5-1.5B Q4`（~1.04GB 默认推荐）与 `3B Q4`（~1.96GB 进阶）两档，`n_ctx=2048` | 1.5B 运行总内存 ~1.4GB 远低于 iOS Jetsam 强杀红线（~2.5–3GB），同时给 8GB+ 新机留高配选择 |
| **ADR-4B** | 技术 / 原生 | 手写 iOS Swift 原生插件 + 官方预编译 `llama.xcframework`（不套第三方黑盒 Flutter 插件） | 彻底掌控 Flutter 3.50+ 注册、后台推理队列、主线程 `eventSink` 与 `didReceiveMemoryWarning` 内存治理 |

---

## 二、M2 端侧离线全链路架构

```mermaid
flowchart TD
    subgraph Dart["Flutter 共享层 (app/lib/)"]
        UI["HomeChatPage + SettingsPage + NotesPage"] --> Providers["Riverpod\nchatProvider / settingsProvider / notesProvider"]
        Providers -->|"依赖倒置 (M1 零重构)"| Engine["ChatEngine 统一接口"]
        Engine -->|"cloudFirst"| Cloud["SseChatClient (M1)"]
        Engine -->|"localOnly"| Local["LocalLlmChatEngine (M2)"]
        Local --> Bridge["LocalLlmBridge 抽象\n(MethodChannel + EventChannel)"]
        Providers --> DL["ModelDownloadService\n(HTTP Range 断点续传 + .part 原子重命名)"]
        Providers --> DB["SqfliteLocalNotesStore\n(本地 SQLite，绝不出端)"]
    end

    subgraph IOS["iOS 原生层 (app/ios/Runner/)"]
        Bridge -->|"com.pocketpilot/local_llm*"| Plugin["LocalLlmPlugin.swift\n(engineBridge.pluginRegistry 注册)"]
        Plugin --> Queue["串行后台队列 inferenceQueue\n+ didReceiveMemoryWarning 防 Jetsam"]
        Queue -->|"C API (#if canImport(llama))"| Llama["llama.xcframework\n(C++ + Apple Metal GPU)"]
        Queue -->|"DispatchQueue.main.async"| Bridge
    end
```

---

## 三、核心工程设计要点（面试 & 排障必懂）

1. **为什么 M1 的 `ChatEngine` 抽象在 M2 立了大功？**
   - `chatEngineProvider` 只需监听 `settingsProvider.inferenceMode` 动态返回 `SseChatClient` 或 `LocalLlmChatEngine`，`ChatNotifier` 与主对话页 UI 零重构。
2. **原生桥接的两条铁律**（[LocalLlmPlugin.swift](file:///Users/zhongzhen/Desktop/pocket-pilot/app/ios/Runner/LocalLlmPlugin.swift)）
   - **推理在后台、回调切主线程**：模型加载和 token 生成全在 `inferenceQueue` 串行执行，每次 `eventSink` 必须 `DispatchQueue.main.async`；
   - **主动防 iOS Jetsam 强杀**：监听 `UIApplication.didReceiveMemoryWarningNotification`，收到警告立刻取消当前推理、释放 `llama_free` / `llama_model_free` 并推送 `memory_warning`。
3. **移动端大文件（1GB+）下载可靠性**（[model_download_service.dart](file:///Users/zhongzhen/Desktop/pocket-pilot/app/lib/services/model_download_service.dart)）
   - 下载先写 `.part`、完成后原子 `rename` 成 `.gguf` 防半残文件损坏；
   - 网络报错保留 `.part`，二次下载自动带 `Range: bytes=<offset>-`，收到 `206 Partial Content` 追加写入；
   - 模型存入 `ApplicationSupport/models/`，并在 iOS 原生侧标记 `isExcludedFromBackup = true` 防撑爆 iCloud；删除模型前先 `unloadModel()` 释放 `mmap` 句柄。
4. **双层编译与可测试隔离**
   - Dart 侧抽 `LocalLlmBridge` 和 `LocalNotesRepository` 接口，单测注入 Fake/内存实现 0 IO 跑通；
   - Swift 侧用 `#if canImport(llama)` 隔离 C API，未链接 XCFramework 时也能编译通过并给出清晰错误码。

---

## 四、M2 真实踩坑与排障思维复盘（7 个硬核现场）

| # | 现象 | 排障第一反应（怎么查） | 根因 | 最终解决 |
|---|---|---|---|---|
| 1 | Xcode 添加 `llama.cpp` SPM 一直卡在 `Starting package resolution...` | 看右上角规则与仓库规模 | `llama.cpp` 仓库巨大且用 `bXXXX` 非 SemVer tag，`Up to Next Major Version` 触发全量 tag 扫描 | 改用官方预编译 `llama-b13023-xcframework.zip`，10 秒接入免编 C++ |
| 2 | `flutter build ios --simulator` 报找不到模拟器库 | 立刻 `cat llama.xcframework/Info.plist` 查包含的切片 | 官方预编译包仅含 `ios-arm64` 与 `macos`，不含 `ios-simulator` | 真机走 `flutter build ios`；若兼顾模拟器在 Xcode Filters 仅勾真机 |
| 3 | 拖入 Xcode 后工作目录看不到文件 | `git diff project.pbxproj` 看 `PBXFileReference` 路径 | 直接从 `~/Downloads` 拖入生成了 `../../../../Downloads/...` 脏外链 | 拷入 `app/ios/Frameworks/`，改 `project.pbxproj` 为 `Frameworks/llama.xcframework`，加 `.gitignore` |
| 4 | 真机编译报 `Cannot find 'llama_sampler_chain_free'` | `grep` 查 `llama.framework/Headers/llama.h` 真实签名 | 新版 `llama.cpp` API 已更名为 `llama_sampler_free` | 修正函数名，9.3s 编译通过（`Runner.app 31.7MB`） |
| 5 | 真机连线调试连环弹窗拦截 `iproxy`、`libusbmuxd` | 判断是否为 macOS Gatekeeper 隔离标记 | Flutter SDK 下载的未公证工具带 `com.apple.quarantine` | 点「完成」并用 `xattr -dr com.apple.quarantine` 一次性解除 `cache/artifacts` |
| 6 | 真机云端模式报 `Connection refused 127.0.0.1:8000` | 看错误 URI + 手机网络状态（5G/热点） | 真机上 `127.0.0.1` 是手机自己；需连热点/同 Wi-Fi 下 Mac 局域网 IP | `ifconfig` 查出热点 IP `172.20.10.2`，通过 `--dart-define=API_BASE_URL=...` 注入 |
| 7 | 模型下载中途报错重头下 + `hf-mirror.com` 极慢 | `curl -D - -H "Range: bytes=0-1023"` 实测速度与 `206` 支持 | 第一版出错删了 `.part` 未做 Range 续传；`hf-mirror` 重定向堵死 `0 B/s` | 升级 HTTP `Range` 断点续传 + 切换阿里云魔搭 `modelscope.cn` 官方源（字节大小完全一致，支持 `206` 无损续传） |

---

## 五、M2 自动化与构建验收汇总
- `cd app && flutter analyze`：**No issues found!**
- `cd app && flutter test`：**9/9 All tests passed!**（含 ADR-1A 隐私不回退、ADR-2A `NoteDraft` 提取、本地备忘 CRUD、`.part` 原子落盘、HTTP `Range` 512B→1024B 断点续传单测）
- `cd app && flutter build ios --no-codesign`：**7.6s 编译通过**（已链接真实 `llama.xcframework` + 豆包风 3D 领航员全套图标）。
