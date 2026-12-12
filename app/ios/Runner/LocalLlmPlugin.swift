import Flutter
import Foundation
import UIKit

#if canImport(llama)
import llama
#endif

/// M2 · iOS 端侧推理原生插件（对齐 `docs/milestones/M2-端侧离线通车/API.md`）
///
/// 关键架构边界：
/// 1. 通过 Flutter 3.50+ `engineBridge.pluginRegistry` 注册，不依赖旧版 `rootViewController`。
/// 2. 推理全部运行在独立串行后台队列 `inferenceQueue`，严禁阻塞主 UI 线程。
/// 3. 所有 `eventSink` 回调必须切回 `DispatchQueue.main.async`，防止 Flutter 引擎线程断言崩溃。
/// 4. 监听 `UIApplication.didReceiveMemoryWarningNotification`，第一时间卸载模型防 Jetsam 强杀。
final class LocalLlmPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private static let methodChannelName = "com.pocketpilot/local_llm"
  private static let eventChannelName = "com.pocketpilot/local_llm_stream"

  private let inferenceQueue = DispatchQueue(
    label: "com.pocketpilot.local_llm.inference",
    qos: .userInitiated
  )
  private let embeddingQueue = DispatchQueue(
    label: "com.pocketpilot.local_llm.embedding",
    qos: .userInitiated
  )
  private let stateLock = NSLock()

  private var eventSink: FlutterEventSink?
  private var loadedModelPath: String?
  private var loadedEmbeddingPath: String?
  private var activeRunId: String?
  private var cancelledRunIds = Set<String>()
  private var backend: LlamaRuntimeBackend?
  private var embeddingBackend: LlamaEmbeddingBackend?

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = LocalLlmPlugin()

    let methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(instance, channel: methodChannel)

    let eventChannel = FlutterEventChannel(
      name: eventChannelName,
      binaryMessenger: registrar.messenger()
    )
    eventChannel.setStreamHandler(instance)
  }

  override init() {
    super.init()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleMemoryWarning),
      name: UIApplication.didReceiveMemoryWarningNotification,
      object: nil
    )
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    unloadModelSync()
    unloadEmbeddingModelSync()
  }

  // MARK: - FlutterStreamHandler

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    stateLock.lock()
    self.eventSink = events
    stateLock.unlock()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stateLock.lock()
    self.eventSink = nil
    stateLock.unlock()
    return nil
  }

  // MARK: - FlutterPlugin MethodChannel

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]

    switch call.method {
    case "loadModel":
      guard let modelPath = args["modelPath"] as? String, !modelPath.isEmpty else {
        result(
          FlutterError(
            code: "INVALID_ARGS",
            message: "缺少 modelPath 参数",
            details: nil
          )
        )
        return
      }
      let nCtx = (args["nCtx"] as? Int) ?? 2048
      let nThreads = (args["nThreads"] as? Int) ?? max(2, ProcessInfo.processInfo.activeProcessorCount - 2)

      inferenceQueue.async { [weak self] in
        guard let self else { return }
        do {
          try self.loadModelSync(path: modelPath, nCtx: nCtx, nThreads: nThreads)
          let modelName = URL(fileURLWithPath: modelPath).lastPathComponent
          DispatchQueue.main.async {
            result(["loaded": true, "modelName": modelName])
          }
        } catch let err as NativeLlamaError {
          DispatchQueue.main.async {
            result(FlutterError(code: err.code, message: err.message, details: nil))
          }
        } catch {
          DispatchQueue.main.async {
            result(
              FlutterError(
                code: "LOAD_FAILED",
                message: "加载本地模型失败：\(error.localizedDescription)",
                details: nil
              )
            )
          }
        }
      }

    case "unloadModel":
      inferenceQueue.async { [weak self] in
        self?.unloadModelSync()
        DispatchQueue.main.async {
          result(["unloaded": true])
        }
      }

    case "startGeneration":
      guard
        let runId = args["runId"] as? String, !runId.isEmpty,
        let prompt = args["prompt"] as? String, !prompt.isEmpty
      else {
        result(
          FlutterError(
            code: "INVALID_ARGS",
            message: "缺少 runId 或 prompt 参数",
            details: nil
          )
        )
        return
      }
      let maxTokens = (args["maxTokens"] as? Int) ?? 512
      let temperature = Float((args["temperature"] as? Double) ?? 0.45)
      let topP = Float((args["topP"] as? Double) ?? 0.90)
      let topK = Int32((args["topK"] as? Int) ?? 40)
      let minP = Float((args["minP"] as? Double) ?? 0.05)
      let repeatPenalty = Float((args["repeatPenalty"] as? Double) ?? 1.12)
      let grammar = args["grammar"] as? String

      stateLock.lock()
      activeRunId = runId
      cancelledRunIds.remove(runId)
      stateLock.unlock()

      // 立即返回 started=true，避免阻塞 MethodChannel；token 通过 EventChannel 异步推送
      result(["started": true])

      inferenceQueue.async { [weak self] in
        self?.runGenerationSync(
          runId: runId,
          prompt: prompt,
          maxTokens: maxTokens,
          temperature: temperature,
          topP: topP,
          topK: topK,
          minP: minP,
          repeatPenalty: repeatPenalty,
          grammar: grammar
        )
      }

    case "stopGeneration":
      if let runId = args["runId"] as? String, !runId.isEmpty {
        stateLock.lock()
        cancelledRunIds.insert(runId)
        stateLock.unlock()
      }
      result(["stopped": true])

    case "getStatus":
      stateLock.lock()
      let status: [String: Any] = [
        "loaded": loadedModelPath != nil,
        "modelPath": loadedModelPath ?? NSNull(),
        "embeddingLoaded": loadedEmbeddingPath != nil,
        "isGenerating": activeRunId != nil,
      ]
      stateLock.unlock()
      result(status)

    case "loadEmbeddingModel":
      guard let modelPath = args["modelPath"] as? String, !modelPath.isEmpty else {
        result(FlutterError(code: "INVALID_ARGS", message: "缺少 embedding modelPath 参数", details: nil))
        return
      }
      let nCtx = (args["nCtx"] as? Int) ?? 512
      let nThreads = (args["nThreads"] as? Int) ?? max(2, ProcessInfo.processInfo.activeProcessorCount - 2)
      embeddingQueue.async { [weak self] in
        guard let self else { return }
        do {
          let dim = try self.loadEmbeddingModelSync(path: modelPath, nCtx: nCtx, nThreads: nThreads)
          DispatchQueue.main.async {
            result(["loaded": true, "dimensions": dim])
          }
        } catch let err as NativeLlamaError {
          DispatchQueue.main.async {
            result(FlutterError(code: err.code, message: err.message, details: nil))
          }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "EMBED_LOAD_FAILED", message: error.localizedDescription, details: nil))
          }
        }
      }

    case "unloadEmbeddingModel":
      embeddingQueue.async { [weak self] in
        self?.unloadEmbeddingModelSync()
        DispatchQueue.main.async {
          result(["unloaded": true])
        }
      }

    case "embedText":
      guard let text = args["text"] as? String, !text.isEmpty else {
        result(FlutterError(code: "INVALID_ARGS", message: "缺少待向量化 text 参数", details: nil))
        return
      }
      embeddingQueue.async { [weak self] in
        guard let self else { return }
        do {
          let vector = try self.embedTextSync(text: text)
          let data = vector.withUnsafeBufferPointer { Data(buffer: $0) }
          let typed = FlutterStandardTypedData(float32: data)
          DispatchQueue.main.async {
            result(typed)
          }
        } catch let err as NativeLlamaError {
          DispatchQueue.main.async {
            result(FlutterError(code: err.code, message: err.message, details: nil))
          }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "EMBED_FAILED", message: error.localizedDescription, details: nil))
          }
        }
      }

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Memory Governance (Jetsam Protection)

  @objc private func handleMemoryWarning() {
    stateLock.lock()
    if let runId = activeRunId {
      cancelledRunIds.insert(runId)
    }
    stateLock.unlock()

    inferenceQueue.async { [weak self] in
      guard let self else { return }
      self.unloadModelSync()
      self.emitEvent([
        "type": "memory_warning",
        "runId": "",
        "message": "检测到 iOS 系统内存警告，已自动卸载本地模型释放内存以防闪退。",
      ])
    }
    embeddingQueue.async { [weak self] in
      self?.unloadEmbeddingModelSync()
    }
  }

  // MARK: - Inference Pipeline (Runs on inferenceQueue)

  private func loadModelSync(path: String, nCtx: Int, nThreads: Int) throws {
    guard FileManager.default.fileExists(atPath: path) else {
      throw NativeLlamaError(code: "MODEL_NOT_FOUND", message: "未找到本地模型文件：\(path)")
    }

    // 排除 1GB+ 模型文件，避免撑爆用户 iCloud 备份
    var fileUrl = URL(fileURLWithPath: path)
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true
    try? fileUrl.setResourceValues(resourceValues)

    stateLock.lock()
    let alreadyLoaded = (loadedModelPath == path && backend != nil)
    stateLock.unlock()
    if alreadyLoaded { return }

    unloadModelSync()

    let runtime = try LlamaRuntimeBackend(modelPath: path, nCtx: Int32(nCtx), nThreads: Int32(nThreads))
    stateLock.lock()
    self.backend = runtime
    self.loadedModelPath = path
    stateLock.unlock()
  }

  private func unloadModelSync() {
    stateLock.lock()
    let oldBackend = backend
    backend = nil
    loadedModelPath = nil
    stateLock.unlock()
    oldBackend?.dispose()
  }

  private func loadEmbeddingModelSync(path: String, nCtx: Int, nThreads: Int) throws -> Int {
    guard FileManager.default.fileExists(atPath: path) else {
      throw NativeLlamaError(code: "MODEL_NOT_FOUND", message: "未找到 Embedding 模型文件：\(path)")
    }
    var fileUrl = URL(fileURLWithPath: path)
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true
    try? fileUrl.setResourceValues(resourceValues)

    stateLock.lock()
    if loadedEmbeddingPath == path, let existing = embeddingBackend {
      stateLock.unlock()
      return existing.dimensions
    }
    stateLock.unlock()

    unloadEmbeddingModelSync()

    let runtime = try LlamaEmbeddingBackend(
      modelPath: path,
      nCtx: Int32(nCtx),
      nThreads: Int32(nThreads)
    )
    stateLock.lock()
    self.embeddingBackend = runtime
    self.loadedEmbeddingPath = path
    stateLock.unlock()
    return runtime.dimensions
  }

  private func unloadEmbeddingModelSync() {
    stateLock.lock()
    let old = embeddingBackend
    embeddingBackend = nil
    loadedEmbeddingPath = nil
    stateLock.unlock()
    old?.dispose()
  }

  private func embedTextSync(text: String) throws -> [Float] {
    stateLock.lock()
    let current = embeddingBackend
    stateLock.unlock()
    guard let current else {
      throw NativeLlamaError(code: "EMBED_NOT_LOADED", message: "Embedding 模型尚未加载。")
    }
    return try current.embed(text: text)
  }

  private func runGenerationSync(
    runId: String,
    prompt: String,
    maxTokens: Int,
    temperature: Float,
    topP: Float,
    topK: Int32,
    minP: Float,
    repeatPenalty: Float,
    grammar: String? = nil
  ) {
    let startTime = Date()
    var firstTokenTime: Date?
    emitEvent(["type": "status", "runId": runId, "stage": "generating"])

    stateLock.lock()
    let currentBackend = backend
    stateLock.unlock()

    guard let currentBackend else {
      emitEvent([
        "type": "error",
        "runId": runId,
        "code": "MODEL_NOT_LOADED",
        "message": "本地模型尚未加载，请重试。",
      ])
      clearActiveRun(runId)
      return
    }

    do {
      let generatedTokens = try currentBackend.generate(
        prompt: prompt,
        maxTokens: maxTokens,
        temperature: temperature,
        topP: topP,
        topK: topK,
        minP: minP,
        repeatPenalty: repeatPenalty,
        grammar: grammar,
        shouldStop: { [weak self] in
          guard let self else { return true }
          self.stateLock.lock()
          let cancelled = self.cancelledRunIds.contains(runId)
          self.stateLock.unlock()
          return cancelled
        },
        onToken: { [weak self] piece in
          if firstTokenTime == nil {
            firstTokenTime = Date()
          }
          self?.emitEvent([
            "type": "token",
            "runId": runId,
            "text": piece,
          ])
        }
      )

      stateLock.lock()
      let wasCancelled = cancelledRunIds.contains(runId)
      stateLock.unlock()

      if !wasCancelled {
        let now = Date()
        let totalSec = max(0.001, now.timeIntervalSince(startTime))
        let latencyMs = Int(totalSec * 1000)
        let ttftMs = Int((firstTokenTime ?? now).timeIntervalSince(startTime) * 1000)
        let decodeSec = max(0.001, now.timeIntervalSince(firstTokenTime ?? startTime))
        let tps = generatedTokens > 0
          ? Double(generatedTokens) / (generatedTokens > 1 ? decodeSec : totalSec)
          : 0.0
        emitEvent([
          "type": "done",
          "runId": runId,
          "latencyMs": latencyMs,
          "ttftMs": ttftMs,
          "completionTokens": generatedTokens,
          "tokensPerSecond": (tps * 10).rounded() / 10,
        ])
      }
    } catch let err as NativeLlamaError {
      emitEvent([
        "type": "error",
        "runId": runId,
        "code": err.code,
        "message": err.message,
      ])
    } catch {
      emitEvent([
        "type": "error",
        "runId": runId,
        "code": "INTERNAL",
        "message": "本地推理执行失败：\(error.localizedDescription)",
      ])
    }

    clearActiveRun(runId)
  }

  private func clearActiveRun(_ runId: String) {
    stateLock.lock()
    if activeRunId == runId {
      activeRunId = nil
    }
    cancelledRunIds.remove(runId)
    stateLock.unlock()
  }

  /// 铁律：所有发往 Flutter EventChannel 的回调必须切回主线程。
  private func emitEvent(_ payload: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.stateLock.lock()
      let sink = self.eventSink
      self.stateLock.unlock()
      sink?(payload)
    }
  }
}

private struct NativeLlamaError: Error {
  let code: String
  let message: String
}

/// M5a · 字节级 UTF-8 流式拼装器（与 Dart 侧 `Utf8StreamByteDecoder` 同构），
/// 防止 Qwen Byte-Level BPE 将单个中文字符拆分为多个 token 时发生丢字或乱码。
private struct Utf8StreamAssembler {
  private var pending: [UInt8] = []

  mutating func append(_ bytes: [UInt8]) -> String {
    guard !bytes.isEmpty else { return "" }
    pending.append(contentsOf: bytes)
    let validLen = Self.validPrefixLength(pending)
    guard validLen > 0 else { return "" }
    let slice = Array(pending[0..<validLen])
    pending.removeFirst(validLen)
    return String(decoding: slice, as: UTF8.self)
  }

  mutating func flush() -> String {
    guard !pending.isEmpty else { return "" }
    let rest = pending
    pending.removeAll(keepingCapacity: false)
    return String(decoding: rest, as: UTF8.self)
  }

  private static func validPrefixLength(_ bytes: [UInt8]) -> Int {
    let n = bytes.count
    guard n > 0 else { return 0 }
    let startCheck = max(0, n - 3)
    var i = n - 1
    while i >= startCheck {
      let b = bytes[i]
      if (b & 0xC0) == 0x80 {
        i -= 1
        continue
      }
      if (b & 0x80) == 0x00 {
        return n
      }
      let expected: Int
      if (b & 0xE0) == 0xC0 {
        expected = 2
      } else if (b & 0xF0) == 0xE0 {
        expected = 3
      } else if (b & 0xF8) == 0xF0 {
        expected = 4
      } else {
        return n
      }
      return (n - i) < expected ? i : n
    }
    return n
  }
}

/// 底层 llama.cpp C API 适配层：
/// - 链接 `llama.xcframework`（通过 Swift Package Manager 添加 `https://github.com/ggml-org/llama.cpp`）后自动走真实 Metal 推理；
/// - 未链接 XCFramework 时保持工程可编译，并给出明确接入指引。
private final class LlamaRuntimeBackend {
  #if canImport(llama)
  private var model: OpaquePointer?
  private var context: OpaquePointer?
  #endif

  init(modelPath: String, nCtx: Int32, nThreads: Int32) throws {
    #if canImport(llama)
    llama_backend_init()
    var modelParams = llama_model_default_params()
    #if targetEnvironment(simulator)
    modelParams.n_gpu_layers = 0
    #else
    modelParams.n_gpu_layers = 99
    #endif
    guard let loadedModel = llama_model_load_from_file(modelPath, modelParams) else {
      throw NativeLlamaError(code: "LOAD_FAILED", message: "llama.cpp 加载 GGUF 失败，请检查文件完整性。")
    }
    var ctxParams = llama_context_default_params()
    ctxParams.n_ctx = UInt32(max(512, nCtx))
    ctxParams.n_batch = 512
    ctxParams.n_threads = nThreads
    ctxParams.n_threads_batch = nThreads
    guard let loadedCtx = llama_init_from_model(loadedModel, ctxParams) else {
      llama_model_free(loadedModel)
      throw NativeLlamaError(code: "OOM", message: "初始化 KV Cache 上下文失败，内存可能不足。")
    }
    self.model = loadedModel
    self.context = loadedCtx
    #else
    throw NativeLlamaError(
      code: "LLAMA_XCFRAMEWORK_MISSING",
      message: "iOS 原生桥接已就绪，但尚未链接 llama.xcframework。请在 Xcode 中通过 Swift Package Manager 添加 https://github.com/ggml-org/llama.cpp 后重新编译。"
    )
    #endif
  }

  func generate(
    prompt: String,
    maxTokens: Int,
    temperature: Float,
    topP: Float,
    topK: Int32,
    minP: Float,
    repeatPenalty: Float,
    grammar: String? = nil,
    shouldStop: () -> Bool,
    onToken: (String) -> Void
  ) throws -> Int {
    #if canImport(llama)
    guard let model, let context else {
      throw NativeLlamaError(code: "MODEL_NOT_LOADED", message: "模型上下文未就绪。")
    }

    // M5a 关键修复 1：每轮生成前必须清空 KV Cache，彻底根治多轮上下文位置错乱与复读崩坏
    if let mem = llama_get_memory(context) {
      llama_memory_clear(mem, true)
    }

    let vocab = llama_model_get_vocab(model)
    let utf8Count = prompt.utf8.count
    let maxTokenBuf = max(64, utf8Count + 32)
    var tokens = [llama_token](repeating: 0, count: maxTokenBuf)
    let nPrompt = Int(
      llama_tokenize(vocab, prompt, Int32(utf8Count), &tokens, Int32(maxTokenBuf), true, true)
    )
    guard nPrompt > 0 else {
      throw NativeLlamaError(code: "TOKENIZE_FAILED", message: "Prompt 分词失败。")
    }
    tokens = Array(tokens.prefix(nPrompt))

    // 上下文安全裁剪：为生成留足余量，防止超 n_ctx 导致 DECODE_FAILED
    let ctxSize = Int(llama_n_ctx(context))
    let maxPromptAllowed = max(128, ctxSize - min(maxTokens, ctxSize / 2) - 32)
    if tokens.count > maxPromptAllowed {
      let headCount = min(192, maxPromptAllowed / 3)
      let tailCount = maxPromptAllowed - headCount
      tokens = Array(tokens.prefix(headCount)) + Array(tokens.suffix(tailCount))
    }

    // 分块预填充（<= n_batch=512），避免较长多轮+RAG Prompt 触发 llama_decode 失败
    let batchLimit = 512
    var offset = 0
    while offset < tokens.count {
      if shouldStop() { return 0 }
      let chunkEnd = min(offset + batchLimit, tokens.count)
      var chunk = Array(tokens[offset..<chunkEnd])
      let batch = llama_batch_get_one(&chunk, Int32(chunk.count))
      if llama_decode(context, batch) != 0 {
        throw NativeLlamaError(code: "DECODE_FAILED", message: "Prompt 预填充解码失败。")
      }
      offset = chunkEnd
    }

    // M5a 关键修复 2：构建适配 Qwen2.5 1.5B/3B 小模型的完整采样链（先 GBNF 语法掩码，再 top_k/top_p/min_p 裁剪与温度采样）
    let sparams = llama_sampler_chain_default_params()
    let sampler = llama_sampler_chain_init(sparams)
    defer { llama_sampler_free(sampler) }
    if let grammar, !grammar.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      if let grammarSampler = llama_sampler_init_grammar(vocab, grammar, "root") {
        llama_sampler_chain_add(sampler, grammarSampler)
      }
    }
    if topK > 0 {
      llama_sampler_chain_add(sampler, llama_sampler_init_top_k(topK))
    }
    if topP > 0 && topP < 1.0 {
      llama_sampler_chain_add(sampler, llama_sampler_init_top_p(topP, 1))
    }
    if minP > 0 && minP < 1.0 {
      llama_sampler_chain_add(sampler, llama_sampler_init_min_p(minP, 1))
    }
    if repeatPenalty > 1.0 {
      let nVocab = llama_vocab_n_tokens(vocab)
      llama_sampler_chain_add(
        sampler,
        llama_sampler_init_penalties(nVocab, 64, repeatPenalty, 0.0, 0.0)
      )
    }
    llama_sampler_chain_add(sampler, llama_sampler_init_temp(max(0.05, temperature)))
    llama_sampler_chain_add(sampler, llama_sampler_init_dist(UInt32.random(in: 0...UInt32.max)))

    var generated = 0
    var pieceBuf = [CChar](repeating: 0, count: 256)
    // M5a 关键修复 3：字节级 UTF-8 流式缓冲器，彻底消除 Qwen Byte-Level BPE 中文跨 token 缺字问题
    var utf8Assembler = Utf8StreamAssembler()

    for _ in 0..<maxTokens {
      if shouldStop() { break }
      let nextToken = llama_sampler_sample(sampler, context, -1)
      if llama_vocab_is_eog(vocab, nextToken) { break }

      let nChars = llama_token_to_piece(vocab, nextToken, &pieceBuf, Int32(pieceBuf.count), 0, false)
      if nChars > 0 {
        let rawBytes = pieceBuf.prefix(Int(nChars)).map { UInt8(bitPattern: $0) }
        let piece = utf8Assembler.append(rawBytes)
        if !piece.isEmpty {
          onToken(piece)
        }
      }

      generated += 1
      var single = nextToken
      let nextBatch = llama_batch_get_one(&single, 1)
      if llama_decode(context, nextBatch) != 0 { break }
    }

    let tail = utf8Assembler.flush()
    if !tail.isEmpty {
      onToken(tail)
    }
    return generated
    #else
    return 0
    #endif
  }

  func dispose() {
    #if canImport(llama)
    if let context { llama_free(context) }
    if let model { llama_model_free(model) }
    context = nil
    model = nil
    #endif
  }
}

/// M3.5 · 底层 llama.cpp Embedding 适配层（专跑 25.2MB bge-small-zh-v1.5 产出 512 维 L2 归一化向量）。
private final class LlamaEmbeddingBackend {
  let dimensions: Int
  #if canImport(llama)
  private var model: OpaquePointer?
  private var context: OpaquePointer?
  private let maxTokens: Int
  #endif

  init(modelPath: String, nCtx: Int32, nThreads: Int32) throws {
    #if canImport(llama)
    llama_backend_init()
    var modelParams = llama_model_default_params()
    #if targetEnvironment(simulator)
    modelParams.n_gpu_layers = 0
    #else
    modelParams.n_gpu_layers = 99
    #endif
    guard let loadedModel = llama_model_load_from_file(modelPath, modelParams) else {
      throw NativeLlamaError(code: "EMBED_LOAD_FAILED", message: "加载 Embedding GGUF 失败。")
    }
    var ctxParams = llama_context_default_params()
    let safeCtx = UInt32(max(256, nCtx))
    ctxParams.n_ctx = safeCtx
    ctxParams.n_batch = safeCtx
    ctxParams.n_ubatch = safeCtx
    ctxParams.n_threads = nThreads
    ctxParams.n_threads_batch = nThreads
    ctxParams.embeddings = true
    ctxParams.pooling_type = LLAMA_POOLING_TYPE_UNSPECIFIED

    guard let loadedCtx = llama_init_from_model(loadedModel, ctxParams) else {
      llama_model_free(loadedModel)
      throw NativeLlamaError(code: "OOM", message: "初始化 Embedding 上下文失败。")
    }
    self.model = loadedModel
    self.context = loadedCtx
    self.maxTokens = Int(safeCtx)
    self.dimensions = Int(llama_model_n_embd(loadedModel))
    #else
    throw NativeLlamaError(
      code: "LLAMA_XCFRAMEWORK_MISSING",
      message: "未链接 llama.xcframework，无法运行端侧 Embedding。"
    )
    #endif
  }

  func embed(text: String) throws -> [Float] {
    #if canImport(llama)
    guard let model, let context else {
      throw NativeLlamaError(code: "EMBED_NOT_LOADED", message: "Embedding 上下文未就绪。")
    }
    let vocab = llama_model_get_vocab(model)
    let utf8Count = text.utf8.count
    let capacity = max(64, utf8Count + 16)
    var tokens = [llama_token](repeating: 0, count: capacity)
    let nTokens = Int(
      llama_tokenize(vocab, text, Int32(utf8Count), &tokens, Int32(capacity), true, true)
    )
    guard nTokens > 0 else {
      throw NativeLlamaError(code: "TOKENIZE_FAILED", message: "Embedding 文本分词失败。")
    }
    let truncated = Array(tokens.prefix(min(nTokens, maxTokens)))

    // 清空上下文缓存，确保每次句向量计算相互独立无污染
    if let mem = llama_get_memory(context) {
      llama_memory_clear(mem, true)
    }

    var mutableTokens = truncated
    let batch = llama_batch_get_one(&mutableTokens, Int32(mutableTokens.count))
    if llama_decode(context, batch) != 0 {
      throw NativeLlamaError(code: "EMBED_DECODE_FAILED", message: "Embedding 前向推理失败。")
    }

    let rawPtr = llama_get_embeddings_seq(context, 0) ?? llama_get_embeddings_ith(context, -1)
    guard let ptr = rawPtr else {
      throw NativeLlamaError(code: "EMBED_EMPTY", message: "未能读取 Embedding 向量输出。")
    }

    var vec = [Float](repeating: 0, count: dimensions)
    var normSq: Float = 0
    for i in 0..<dimensions {
      let v = ptr[i]
      vec[i] = v
      normSq += v * v
    }
    if normSq > 0 {
      let invNorm = 1.0 / sqrt(normSq)
      for i in 0..<dimensions {
        vec[i] *= invNorm
      }
    }
    return vec
    #else
    return []
    #endif
  }

  func dispose() {
    #if canImport(llama)
    if let context { llama_free(context) }
    if let model { llama_model_free(model) }
    context = nil
    model = nil
    #endif
  }
}
