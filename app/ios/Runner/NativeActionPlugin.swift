import AVFoundation
import EventKit
import Flutter
import Photos
import PhotosUI
import Speech
import UIKit
import Vision
#if canImport(AppIntents)
import AppIntents
#endif

/// M4/M5c/M6b 原生行动力插件：
/// - M4a：iOS EventKit 日历权限管理与 CRUD（串行后台队列，回包统一切回主线程）
/// - M4d：PHPicker 隐私单图选择 + Apple Vision 100% 离线中英文 OCR（原图字节永不出原生作用域）
/// - M5c：AVAudioEngine + SFSpeechRecognizer 实时流式语音听写（离线优先 + 隐私硬锁）
/// - M6b：EventKit Reminders 提醒事项 CRUD + pocketpilot:// 深链分发 + iOS 16+ AppIntents 锁屏/Siri 快捷入口
final class NativeActionPlugin: NSObject, FlutterPlugin, FlutterStreamHandler, PHPickerViewControllerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
  private static let channelName = "com.pocketpilot/native_actions"
  private static let speechStreamChannelName = "com.pocketpilot/speech_stream"
  private static let deepLinkStreamChannelName = "com.pocketpilot/deep_link_stream"

  private static weak var sharedInstance: NativeActionPlugin?
  private static var pendingDeepLinkUrl: String?

  // 线程安全懒加载 EventKit 与 AudioEngine：严禁在启动注册阶段在主线程同步建连 calaccessd / CoreAudio，大幅降低冷启动耗时
  private let eventStoreLock = NSLock()
  private var _eventStore: EKEventStore?
  private var eventStore: EKEventStore {
    eventStoreLock.lock()
    defer { eventStoreLock.unlock() }
    if let existing = _eventStore { return existing }
    let created = EKEventStore()
    _eventStore = created
    return created
  }
  private let calendarQueue = DispatchQueue(label: "com.pocketpilot.calendar", qos: .userInitiated)
  private let reminderQueue = DispatchQueue(label: "com.pocketpilot.reminder", qos: .userInitiated)
  private let ocrQueue = DispatchQueue(label: "com.pocketpilot.ocr", qos: .userInitiated)
  private var pendingOcrResult: FlutterResult?
  private var pendingOcrMultiple: Bool = false
  private var pendingOcrLanguages: [String] = ["zh-Hans", "zh-Hant", "en-US"]

  // M6b 深链事件流处理器
  private let deepLinkStreamHandler = DeepLinkStreamHandler()

  // M5c 语音听写状态（仅在首次点麦克风时懒创建 AVAudioEngine，零冷启动开销）
  private var speechEventSink: FlutterEventSink?
  private var audioEngine: AVAudioEngine?
  private var speechRecognizer: SFSpeechRecognizer?
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private var lastSpeechLevelEmitAt: TimeInterval = 0
  private var latestTranscript: String = ""
  private var activeSpeechOnDevice: Bool = true
  private var isStoppingSpeech: Bool = false

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    let speechEventChannel = FlutterEventChannel(
      name: speechStreamChannelName,
      binaryMessenger: registrar.messenger()
    )
    let deepLinkChannel = FlutterEventChannel(
      name: deepLinkStreamChannelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = NativeActionPlugin()
    sharedInstance = instance
    registrar.addMethodCallDelegate(instance, channel: channel)
    speechEventChannel.setStreamHandler(instance)
    deepLinkChannel.setStreamHandler(instance.deepLinkStreamHandler)
  }

  /// 由 SceneDelegate / AppIntents 在主线程分发 `pocketpilot://` 深链动作。
  static func dispatchDeepLink(_ urlString: String) {
    DispatchQueue.main.async {
      if let inst = sharedInstance, inst.deepLinkStreamHandler.emit(urlString) {
        return
      }
      pendingDeepLinkUrl = urlString
    }
  }

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    speechEventSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    speechEventSink = nil
    return nil
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getCalendarPermissionStatus":
      result(currentCalendarPermissionString())

    case "requestCalendarPermission":
      requestCalendarPermission(result: result)

    case "openAppSettings":
      openAppSettings(result: result)

    case "listCalendarEvents":
      handleListEvents(call: call, result: result)

    case "createCalendarEvent":
      handleCreateEvent(call: call, result: result)

    case "updateCalendarEvent":
      handleUpdateEvent(call: call, result: result)

    case "deleteCalendarEvent":
      handleDeleteEvent(call: call, result: result)

    case "pickAndRecognizeText":
      handlePickAndRecognizeText(call: call, result: result, selectionLimit: 1, multiple: false)

    case "pickMultipleAndRecognizeText":
      let args = call.arguments as? [String: Any]
      let maxCount = min(5, max(1, (args?["maxCount"] as? Int) ?? 5))
      handlePickAndRecognizeText(call: call, result: result, selectionLimit: maxCount, multiple: true)

    case "capturePhotoAndRecognizeText":
      handleCapturePhotoAndRecognizeText(call: call, result: result)

    case "fetchRecentScreenshots":
      handleFetchRecentScreenshots(call: call, result: result)

    case "getSpeechPermissionStatus":
      result(currentSpeechPermissionString())

    case "requestSpeechPermission":
      requestSpeechPermission(result: result)

    case "startSpeechListening":
      handleStartSpeechListening(call: call, result: result)

    case "stopSpeechListening":
      handleStopSpeechListening(result: result)

    case "cancelSpeechListening":
      handleCancelSpeechListening(result: result)

    case "getReminderPermissionStatus":
      result(currentReminderPermissionString())

    case "requestReminderPermission":
      requestReminderPermission(result: result)

    case "listReminders":
      handleListReminders(call: call, result: result)

    case "createReminder":
      handleCreateReminder(call: call, result: result)

    case "completeReminder":
      handleCompleteReminder(call: call, result: result)

    case "snoozeReminder":
      handleSnoozeReminder(call: call, result: result)

    case "deleteReminder":
      handleDeleteReminder(call: call, result: result)

    case "consumeInitialDeepLink":
      let link = Self.pendingDeepLinkUrl
      Self.pendingDeepLinkUrl = nil
      result(link)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Calendar Permission

  private func currentCalendarPermissionString() -> String {
    let status = EKEventStore.authorizationStatus(for: .event)
    if #available(iOS 17.0, *) {
      switch status {
      case .fullAccess:
        return "granted"
      case .writeOnly, .denied:
        return "denied"
      case .restricted:
        return "restricted"
      case .notDetermined:
        return "notDetermined"
      @unknown default:
        return "denied"
      }
    } else {
      switch status {
      case .authorized:
        return "granted"
      case .denied:
        return "denied"
      case .restricted:
        return "restricted"
      case .notDetermined:
        return "notDetermined"
      @unknown default:
        return "denied"
      }
    }
  }

  private func isCalendarGranted() -> Bool {
    return currentCalendarPermissionString() == "granted"
  }

  private func requestCalendarPermission(result: @escaping FlutterResult) {
    if #available(iOS 17.0, *) {
      eventStore.requestFullAccessToEvents { [weak self] granted, error in
        DispatchQueue.main.async {
          if let error = error {
            result(
              FlutterError(
                code: "INTERNAL_ERROR",
                message: "申请日历权限失败：\(error.localizedDescription)",
                details: nil
              )
            )
            return
          }
          if granted {
            result("granted")
          } else {
            result(self?.currentCalendarPermissionString() ?? "denied")
          }
        }
      }
    } else {
      eventStore.requestAccess(to: .event) { [weak self] granted, error in
        DispatchQueue.main.async {
          if let error = error {
            result(
              FlutterError(
                code: "INTERNAL_ERROR",
                message: "申请日历权限失败：\(error.localizedDescription)",
                details: nil
              )
            )
            return
          }
          if granted {
            result("granted")
          } else {
            result(self?.currentCalendarPermissionString() ?? "denied")
          }
        }
      }
    }
  }

  private func openAppSettings(result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      guard let url = URL(string: UIApplication.openSettingsURLString),
            UIApplication.shared.canOpenURL(url)
      else {
        result(false)
        return
      }
      UIApplication.shared.open(url, options: [:]) { success in
        result(success)
      }
    }
  }

  // MARK: - Calendar CRUD

  private func handleListEvents(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard isCalendarGranted() else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "未授予日历访问权限", details: nil))
      return
    }
    guard let args = call.arguments as? [String: Any],
          let startMs = (args["startMs"] as? NSNumber)?.doubleValue,
          let endMs = (args["endMs"] as? NSNumber)?.doubleValue
    else {
      result(FlutterError(code: "INVALID_ARGUMENT", message: "缺少 startMs 或 endMs", details: nil))
      return
    }

    let startDate = Date(timeIntervalSince1970: startMs / 1000.0)
    let endDate = Date(timeIntervalSince1970: endMs / 1000.0)

    calendarQueue.async { [weak self] in
      guard let self = self else { return }
      let predicate = self.eventStore.predicateForEvents(
        withStart: startDate,
        end: endDate,
        calendars: nil
      )
      let events = self.eventStore.events(matching: predicate)
        .sorted { $0.startDate < $1.startDate }
        .map { self.serializeEvent($0) }
      DispatchQueue.main.async {
        result(events)
      }
    }
  }

  private func handleCreateEvent(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard isCalendarGranted() else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "未授予日历访问权限", details: nil))
      return
    }
    guard let args = call.arguments as? [String: Any],
          let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !title.isEmpty,
          let startMs = (args["startMs"] as? NSNumber)?.doubleValue,
          let endMs = (args["endMs"] as? NSNumber)?.doubleValue
    else {
      result(FlutterError(code: "INVALID_ARGUMENT", message: "日程标题或时间参数无效", details: nil))
      return
    }

    let isAllDay = (args["isAllDay"] as? Bool) ?? false
    let location = args["location"] as? String
    let notes = args["notes"] as? String

    calendarQueue.async { [weak self] in
      guard let self = self else { return }
      guard let defaultCal = self.eventStore.defaultCalendarForNewEvents else {
        DispatchQueue.main.async {
          result(FlutterError(code: "INTERNAL_ERROR", message: "未找到可写入的默认系统日历", details: nil))
        }
        return
      }

      let event = EKEvent(eventStore: self.eventStore)
      event.calendar = defaultCal
      event.title = title
      event.startDate = Date(timeIntervalSince1970: startMs / 1000.0)
      event.endDate = Date(timeIntervalSince1970: endMs / 1000.0)
      event.isAllDay = isAllDay
      event.location = location
      event.notes = notes

      do {
        try self.eventStore.save(event, span: .thisEvent, commit: true)
        let payload = self.serializeEvent(event)
        DispatchQueue.main.async {
          result(payload)
        }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "INTERNAL_ERROR",
              message: "写入系统日历失败：\(error.localizedDescription)",
              details: nil
            )
          )
        }
      }
    }
  }

  private func handleUpdateEvent(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard isCalendarGranted() else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "未授予日历访问权限", details: nil))
      return
    }
    guard let args = call.arguments as? [String: Any],
          let eventId = args["eventId"] as? String,
          !eventId.isEmpty,
          let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !title.isEmpty,
          let startMs = (args["startMs"] as? NSNumber)?.doubleValue,
          let endMs = (args["endMs"] as? NSNumber)?.doubleValue
    else {
      result(FlutterError(code: "INVALID_ARGUMENT", message: "更新日程参数不完整", details: nil))
      return
    }

    let isAllDay = (args["isAllDay"] as? Bool) ?? false
    let location = args["location"] as? String
    let notes = args["notes"] as? String

    calendarQueue.async { [weak self] in
      guard let self = self else { return }
      guard let event = self.eventStore.event(withIdentifier: eventId) else {
        DispatchQueue.main.async {
          result(FlutterError(code: "NOT_FOUND", message: "未找到对应日历事件", details: nil))
        }
        return
      }

      event.title = title
      event.startDate = Date(timeIntervalSince1970: startMs / 1000.0)
      event.endDate = Date(timeIntervalSince1970: endMs / 1000.0)
      event.isAllDay = isAllDay
      event.location = location
      event.notes = notes

      do {
        try self.eventStore.save(event, span: .thisEvent, commit: true)
        let payload = self.serializeEvent(event)
        DispatchQueue.main.async {
          result(payload)
        }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "INTERNAL_ERROR",
              message: "更新系统日历失败：\(error.localizedDescription)",
              details: nil
            )
          )
        }
      }
    }
  }

  private func handleDeleteEvent(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard isCalendarGranted() else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "未授予日历访问权限", details: nil))
      return
    }
    guard let args = call.arguments as? [String: Any],
          let eventId = args["eventId"] as? String,
          !eventId.isEmpty
    else {
      result(FlutterError(code: "INVALID_ARGUMENT", message: "缺少 eventId", details: nil))
      return
    }

    calendarQueue.async { [weak self] in
      guard let self = self else { return }
      guard let event = self.eventStore.event(withIdentifier: eventId) else {
        DispatchQueue.main.async {
          result(FlutterError(code: "NOT_FOUND", message: "未找到待删除的日历事件", details: nil))
        }
        return
      }

      do {
        try self.eventStore.remove(event, span: .thisEvent, commit: true)
        DispatchQueue.main.async {
          result(["deleted": true, "eventId": eventId])
        }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "INTERNAL_ERROR",
              message: "删除系统日历失败：\(error.localizedDescription)",
              details: nil
            )
          )
        }
      }
    }
  }

  private func serializeEvent(_ event: EKEvent) -> [String: Any] {
    var dict: [String: Any] = [
      "eventId": event.eventIdentifier ?? UUID().uuidString,
      "title": event.title ?? "无标题日程",
      "startMs": Int(event.startDate.timeIntervalSince1970 * 1000.0),
      "endMs": Int(event.endDate.timeIntervalSince1970 * 1000.0),
      "isAllDay": event.isAllDay,
      "calendarName": event.calendar?.title ?? "",
    ]
    if let location = event.location, !location.isEmpty {
      dict["location"] = location
    }
    if let notes = event.notes, !notes.isEmpty {
      dict["notes"] = notes
    }
    return dict
  }

  // MARK: - M4d Offline Screenshot OCR (PHPicker + Vision)

  private func handlePickAndRecognizeText(
    call: FlutterMethodCall,
    result: @escaping FlutterResult,
    selectionLimit: Int = 1,
    multiple: Bool = false
  ) {
    if pendingOcrResult != nil {
      result(FlutterError(code: "BUSY", message: "已有截图识别正在进行中", details: nil))
      return
    }
    if let args = call.arguments as? [String: Any],
       let langs = args["languages"] as? [String],
       !langs.isEmpty {
      pendingOcrLanguages = langs
    } else {
      pendingOcrLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    }

    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      guard let presenter = self.topViewController() else {
        result(FlutterError(code: "INTERNAL_ERROR", message: "无法找到当前视图控制器打开相册", details: nil))
        return
      }

      var config = PHPickerConfiguration()
      config.selectionLimit = selectionLimit
      config.filter = .images

      let picker = PHPickerViewController(configuration: config)
      picker.delegate = self
      self.pendingOcrResult = result
      self.pendingOcrMultiple = multiple
      presenter.present(picker, animated: true)
    }
  }

  private func handleCapturePhotoAndRecognizeText(
    call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    if pendingOcrResult != nil {
      result(FlutterError(code: "BUSY", message: "已有图片识别正在进行中", details: nil))
      return
    }
    guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
      result(FlutterError(code: "CAMERA_UNAVAILABLE", message: "当前设备不支持相机拍照（模拟器请使用相册选图）", details: nil))
      return
    }
    if let args = call.arguments as? [String: Any],
       let langs = args["languages"] as? [String],
       !langs.isEmpty {
      pendingOcrLanguages = langs
    } else {
      pendingOcrLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    }

    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      guard let presenter = self.topViewController() else {
        result(FlutterError(code: "INTERNAL_ERROR", message: "无法找到当前视图控制器打开相机", details: nil))
        return
      }
      let camera = UIImagePickerController()
      camera.sourceType = .camera
      camera.delegate = self
      self.pendingOcrResult = result
      self.pendingOcrMultiple = false
      presenter.present(camera, animated: true)
    }
  }

  func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
    picker.dismiss(animated: true)
    guard let callback = pendingOcrResult else { return }
    pendingOcrResult = nil
    callback([
      "cancelled": true,
      "text": "",
      "lineCount": 0,
      "confidence": 0.0,
      "thumbnailPath": "",
    ])
  }

  func imagePickerController(
    _ picker: UIImagePickerController,
    didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
  ) {
    picker.dismiss(animated: true)
    guard let callback = pendingOcrResult else { return }
    pendingOcrResult = nil
    guard let image = info[.originalImage] as? UIImage, let cgImage = image.cgImage else {
      callback(FlutterError(code: "OCR_FAILED", message: "无法获取拍摄的照片", details: nil))
      return
    }
    let languages = pendingOcrLanguages
    ocrQueue.async { [weak self] in
      guard let self = self else { return }
      let thumbPath = self.saveCompressedThumbnail(image: image, prefix: "cam")
      let (text, lineCount, conf) = self.recognizeTextWithStatsSync(
        cgImage: cgImage,
        languages: languages
      )
      DispatchQueue.main.async {
        callback([
          "cancelled": false,
          "text": text,
          "lineCount": lineCount,
          "confidence": conf,
          "thumbnailPath": thumbPath,
        ])
      }
    }
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let callback = pendingOcrResult else { return }
    let isMultiple = pendingOcrMultiple
    pendingOcrResult = nil
    pendingOcrMultiple = false

    if results.isEmpty {
      callback(
        isMultiple
          ? ["cancelled": true, "items": []]
          : ["cancelled": true, "text": "", "lineCount": 0, "confidence": 0.0, "thumbnailPath": ""]
      )
      return
    }

    let languages = pendingOcrLanguages
    if !isMultiple {
      let provider = results[0].itemProvider
      guard provider.canLoadObject(ofClass: UIImage.self) else {
        callback(FlutterError(code: "OCR_FAILED", message: "所选项目不是可识别的图片", details: nil))
        return
      }
      provider.loadObject(ofClass: UIImage.self) { [weak self] object, error in
        guard let self = self else { return }
        if let error = error {
          DispatchQueue.main.async {
            callback(FlutterError(code: "OCR_FAILED", message: "读取图片失败：\(error.localizedDescription)", details: nil))
          }
          return
        }
        guard let image = object as? UIImage, let cgImage = image.cgImage else {
          DispatchQueue.main.async {
            callback(FlutterError(code: "OCR_FAILED", message: "图片解码失败", details: nil))
          }
          return
        }
        self.ocrQueue.async {
          let thumbPath = self.saveCompressedThumbnail(image: image, prefix: "pick")
          let (text, lineCount, conf) = self.recognizeTextWithStatsSync(cgImage: cgImage, languages: languages)
          DispatchQueue.main.async {
            callback([
              "cancelled": false,
              "text": text,
              "lineCount": lineCount,
              "confidence": conf,
              "thumbnailPath": thumbPath,
            ])
          }
        }
      }
      return
    }

    // M10a 多图串行加载与离线 OCR
    let group = DispatchGroup()
    let itemsLock = NSLock()
    var loadedImages: [(Int, UIImage)] = []
    for (idx, res) in results.enumerated() {
      let provider = res.itemProvider
      guard provider.canLoadObject(ofClass: UIImage.self) else { continue }
      group.enter()
      provider.loadObject(ofClass: UIImage.self) { object, _ in
        if let img = object as? UIImage {
          itemsLock.lock()
          loadedImages.append((idx, img))
          itemsLock.unlock()
        }
        group.leave()
      }
    }
    group.notify(queue: ocrQueue) { [weak self] in
      guard let self = self else { return }
      let sortedImages = loadedImages.sorted { $0.0 < $1.0 }
      var outItems: [[String: Any]] = []
      for (idx, img) in sortedImages {
        autoreleasepool {
          guard let cgImage = img.cgImage else { return }
          let thumbPath = self.saveCompressedThumbnail(image: img, prefix: "multi_\(idx)")
          let (text, lineCount, conf) = self.recognizeTextWithStatsSync(cgImage: cgImage, languages: languages)
          outItems.append([
            "text": text,
            "lineCount": lineCount,
            "confidence": conf,
            "thumbnailPath": thumbPath,
          ])
        }
      }
      DispatchQueue.main.async {
        callback(["cancelled": false, "items": outItems])
      }
    }
  }

  private func saveCompressedThumbnail(image: UIImage, prefix: String) -> String {
    let appSupportDir =
      FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    let thumbDir = appSupportDir.appendingPathComponent("shot_thumbs", isDirectory: true)
    try? FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)
    let thumbFile = thumbDir.appendingPathComponent(
      "\(prefix)_\(Int(Date().timeIntervalSince1970 * 1000)).jpg"
    )
    let thumbImg = scaledThumbnail(image: image, maxDimension: 360)
    if let jpeg = thumbImg.jpegData(compressionQuality: 0.72) {
      try? jpeg.write(to: thumbFile, options: .atomic)
      return thumbFile.path
    }
    return ""
  }

  /// M10a：统一版面同行重建与 UI 噪声清洗（过滤顶部/底部状态栏、合并同行左右对齐文本、清洗孤立导航符号）。
  private func recognizeTextWithStatsSync(
    cgImage: CGImage,
    languages: [String] = ["zh-Hans", "zh-Hant", "en-US"]
  ) -> (text: String, lineCount: Int, confidence: Double) {
    var outLines: [String] = []
    var confidenceSum: Float = 0
    var confidenceCount = 0

    let request = VNRecognizeTextRequest { req, _ in
      let rawObservations = (req.results as? [VNRecognizedTextObservation]) ?? []
      let filtered = rawObservations.filter { obs in
        let midY = obs.boundingBox.origin.y + obs.boundingBox.size.height * 0.5
        return midY <= 0.94 && midY >= 0.04
      }
      let observations = filtered.isEmpty ? rawObservations : filtered
      let sorted = observations.sorted { lhs, rhs in
        if abs(lhs.boundingBox.origin.y - rhs.boundingBox.origin.y) > 0.015 {
          return lhs.boundingBox.origin.y > rhs.boundingBox.origin.y
        }
        return lhs.boundingBox.origin.x < rhs.boundingBox.origin.x
      }

      let noiseTokens: Set<String> = ["<", ">", "×", "•", "·", "←", "→", "|", "...", "…", "关闭", "分享"]
      var rows: [(y: CGFloat, parts: [String])] = []

      for obs in sorted {
        guard let candidate = obs.topCandidates(1).first else { continue }
        let s = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || noiseTokens.contains(s) { continue }
        // 过滤仅由标点或单个无意义符号组成的噪声
        if s.count == 1 && !s.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || ($0.value >= 0x4E00 && $0.value <= 0x9FFF) }) {
          continue
        }
        let y = obs.boundingBox.origin.y
        if let lastIdx = rows.indices.last, abs(rows[lastIdx].y - y) < 0.015 {
          rows[lastIdx].parts.append(s)
        } else {
          rows.append((y: y, parts: [s]))
        }
        confidenceSum += candidate.confidence
        confidenceCount += 1
      }

      outLines = rows.map { $0.parts.joined(separator: " ") }.filter { !$0.isEmpty }
    }

    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.recognitionLanguages = languages
    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    try? handler.perform([request])

    let avgConfidence = confidenceCount == 0 ? 0.0 : Double(confidenceSum / Float(confidenceCount))
    return (outLines.joined(separator: "\n"), outLines.count, avgConfidence)
  }

  /// M9b：离线批量读取系统截屏相册（仅在本地执行 Vision OCR 与缩略图缓存，原图不上传）。
  private func handleFetchRecentScreenshots(
    call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    let args = call.arguments as? [String: Any]
    let limit = max(1, min(50, (args?["limit"] as? Int) ?? 15))
    let sinceEpochMs = (args?["sinceEpochMs"] as? NSNumber)?.doubleValue ?? 0

    let processAuthorized: () -> Void = {
      self.ocrQueue.async {
        let collections = PHAssetCollection.fetchAssetCollections(
          with: .smartAlbum,
          subtype: .smartAlbumScreenshots,
          options: nil
        )
        guard let screenshotAlbum = collections.firstObject else {
          DispatchQueue.main.async {
            result(["granted": true, "items": []])
          }
          return
        }

        let fetchOptions = PHFetchOptions()
        fetchOptions.sortDescriptors = [
          NSSortDescriptor(key: "creationDate", ascending: false)
        ]
        fetchOptions.fetchLimit = limit
        if sinceEpochMs > 0 {
          let sinceDate = Date(timeIntervalSince1970: sinceEpochMs / 1000.0)
          fetchOptions.predicate = NSPredicate(format: "creationDate > %@", sinceDate as NSDate)
        }

        let assets = PHAsset.fetchAssets(in: screenshotAlbum, options: fetchOptions)
        let imageManager = PHImageManager.default()
        let reqOptions = PHImageRequestOptions()
        reqOptions.isSynchronous = true
        reqOptions.deliveryMode = .highQualityFormat
        reqOptions.isNetworkAccessAllowed = false

        var items: [[String: Any]] = []
        let appSupportDir =
          FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
          ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let thumbDir = appSupportDir.appendingPathComponent("shot_thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: thumbDir, withIntermediateDirectories: true)

        assets.enumerateObjects { asset, _, _ in
          autoreleasepool {
            var extractedImage: UIImage?
            let targetSize = CGSize(width: 1200, height: 2600)
            imageManager.requestImage(
              for: asset,
              targetSize: targetSize,
              contentMode: .aspectFit,
              options: reqOptions
            ) { img, _ in
              extractedImage = img
            }
            guard let image = extractedImage, let cgImage = image.cgImage else {
              return
            }

            let ocrText = self.recognizeTextWithStatsSync(cgImage: cgImage).text
            let thumbFile = thumbDir.appendingPathComponent(
              "shot_\(asset.localIdentifier.replacingOccurrences(of: "/", with: "_")).jpg"
            )
            var thumbPath = ""
            let thumbImg = self.scaledThumbnail(image: image, maxDimension: 360)
            if let jpeg = thumbImg.jpegData(compressionQuality: 0.72) {
              try? jpeg.write(to: thumbFile, options: .atomic)
              thumbPath = thumbFile.path
            }
            let capturedAtMs = Int((asset.creationDate ?? Date()).timeIntervalSince1970 * 1000.0)
            items.append([
              "assetId": asset.localIdentifier,
              "capturedAtMs": capturedAtMs,
              "thumbnailPath": thumbPath,
              "ocrText": ocrText,
              "width": asset.pixelWidth,
              "height": asset.pixelHeight,
            ])
          }
        }

        DispatchQueue.main.async {
          result(["granted": true, "items": items])
        }
      }
    }

    let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    if status == .authorized || status == .limited {
      processAuthorized()
    } else if status == .notDetermined {
      PHPhotoLibrary.requestAuthorization(for: .readWrite) { newStatus in
        if newStatus == .authorized || newStatus == .limited {
          processAuthorized()
        } else {
          DispatchQueue.main.async {
            result(["granted": false, "items": []])
          }
        }
      }
    } else {
      result(["granted": false, "items": []])
    }
  }

  private func recognizeTextSync(cgImage: CGImage) -> String {
    var recognizedLines: [String] = []
    let request = VNRecognizeTextRequest { req, _ in
      let rawObservations = (req.results as? [VNRecognizedTextObservation]) ?? []
      let filtered = rawObservations.filter { obs in
        let midY = obs.boundingBox.origin.y + obs.boundingBox.size.height * 0.5
        return midY <= 0.94 && midY >= 0.04
      }
      let observations = filtered.isEmpty ? rawObservations : filtered
      let sorted = observations.sorted { lhs, rhs in
        if abs(lhs.boundingBox.origin.y - rhs.boundingBox.origin.y) > 0.02 {
          return lhs.boundingBox.origin.y > rhs.boundingBox.origin.y
        }
        return lhs.boundingBox.origin.x < rhs.boundingBox.origin.x
      }
      for obs in sorted {
        if let top = obs.topCandidates(1).first {
          let s = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
          if !s.isEmpty { recognizedLines.append(s) }
        }
      }
    }
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    try? handler.perform([request])
    return recognizedLines.joined(separator: "\n")
  }

  private func scaledThumbnail(image: UIImage, maxDimension: CGFloat) -> UIImage {
    let size = image.size
    let maxSide = max(size.width, size.height)
    guard maxSide > maxDimension, maxSide > 0 else {
      return image
    }
    let scale = maxDimension / maxSide
    let targetSize = CGSize(width: size.width * scale, height: size.height * scale)
    let renderer = UIGraphicsImageRenderer(size: targetSize)
    return renderer.image { _ in
      image.draw(in: CGRect(origin: .zero, size: targetSize))
    }
  }

  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let root = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow })?.rootViewController
    var current = root
    while let presented = current?.presentedViewController {
      current = presented
    }
    return current
  }

  // MARK: - M5c Speech Recognition (AVAudioEngine + SFSpeechRecognizer)

  private func emitSpeechEvent(_ payload: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      self?.speechEventSink?(payload)
    }
  }

  private func currentMicPermissionState() -> String {
    if #available(iOS 17.0, *) {
      switch AVAudioApplication.shared.recordPermission {
      case .granted: return "granted"
      case .denied: return "denied"
      case .undetermined: return "notDetermined"
      @unknown default: return "denied"
      }
    } else {
      switch AVAudioSession.sharedInstance().recordPermission {
      case .granted: return "granted"
      case .denied: return "denied"
      case .undetermined: return "notDetermined"
      @unknown default: return "denied"
      }
    }
  }

  private func currentSpeechAuthState() -> String {
    switch SFSpeechRecognizer.authorizationStatus() {
    case .authorized: return "granted"
    case .notDetermined: return "notDetermined"
    case .denied: return "denied"
    case .restricted: return "restricted"
    @unknown default: return "denied"
    }
  }

  private func currentSpeechPermissionString() -> String {
    let mic = currentMicPermissionState()
    let speech = currentSpeechAuthState()
    if mic == "granted" && speech == "granted" {
      return "granted"
    }
    if speech == "restricted" {
      return "restricted"
    }
    if mic == "denied" || speech == "denied" {
      return "denied"
    }
    return "notDetermined"
  }

  private func requestSpeechPermission(result: @escaping FlutterResult) {
    let requestSpeechAuth = { [weak self] in
      SFSpeechRecognizer.requestAuthorization { _ in
        DispatchQueue.main.async {
          result(self?.currentSpeechPermissionString() ?? "denied")
        }
      }
    }

    if #available(iOS 17.0, *) {
      AVAudioApplication.requestRecordPermission { granted in
        if granted {
          requestSpeechAuth()
        } else {
          DispatchQueue.main.async {
            result("denied")
          }
        }
      }
    } else {
      AVAudioSession.sharedInstance().requestRecordPermission { granted in
        if granted {
          requestSpeechAuth()
        } else {
          DispatchQueue.main.async {
            result("denied")
          }
        }
      }
    }
  }

  private func handleStartSpeechListening(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard currentSpeechPermissionString() == "granted" else {
      result(
        FlutterError(
          code: "PERMISSION_DENIED",
          message: "未开启麦克风或语音识别权限，请前往系统设置开启。",
          details: nil
        )
      )
      return
    }

    let args = call.arguments as? [String: Any] ?? [:]
    let localeId = (args["locale"] as? String) ?? "zh-CN"
    let preferOnDevice = (args["preferOnDevice"] as? Bool) ?? false
    let requireOnDeviceOnly = (args["requireOnDeviceOnly"] as? Bool) ?? false
    let contextualStrings = (args["contextualStrings"] as? [String] ?? [])
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }

    cleanupSpeechSession()

    guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)),
      recognizer.isAvailable
    else {
      result(
        FlutterError(
          code: "RECOGNIZER_UNAVAILABLE",
          message: "系统语音识别器当前不可用，请稍后重试。",
          details: nil
        )
      )
      return
    }

    let supportsOnDevice = recognizer.supportsOnDeviceRecognition
    if requireOnDeviceOnly && !supportsOnDevice {
      result(
        FlutterError(
          code: "ON_DEVICE_UNAVAILABLE",
          message: "当前设备未下载离线中文语音包，仅本地隐私模式已阻止上传语音到云端。",
          details: nil
        )
      )
      return
    }

    let useOnDevice = requireOnDeviceOnly || (preferOnDevice && supportsOnDevice)
    speechRecognizer = recognizer
    activeSpeechOnDevice = useOnDevice
    latestTranscript = ""
    isStoppingSpeech = false

    let audioSession = AVAudioSession.sharedInstance()
    do {
      try audioSession.setCategory(.record, mode: .measurement, options: [.duckOthers])
      try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
    } catch {
      result(
        FlutterError(
          code: "AUDIO_SESSION_FAILED",
          message: "初始化麦克风音频会话失败：\(error.localizedDescription)",
          details: nil
        )
      )
      return
    }

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.taskHint = .dictation
    if !contextualStrings.isEmpty {
      request.contextualStrings = contextualStrings
    }
    if #available(iOS 16.0, *) {
      request.addsPunctuation = true
    }
    request.requiresOnDeviceRecognition = useOnDevice
    recognitionRequest = request

    let engine = audioEngine ?? AVAudioEngine()
    audioEngine = engine
    let inputNode = engine.inputNode
    let recordingFormat = inputNode.outputFormat(forBus: 0)
    inputNode.removeTap(onBus: 0)
    inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
      guard let self else { return }
      self.recognitionRequest?.append(buffer)
      self.emitNormalizedAudioLevel(from: buffer)
    }

    engine.prepare()
    do {
      try engine.start()
    } catch {
      cleanupSpeechSession()
      result(
        FlutterError(
          code: "AUDIO_ENGINE_FAILED",
          message: "启动麦克风采集失败：\(error.localizedDescription)",
          details: nil
        )
      )
      return
    }

    recognitionTask = recognizer.recognitionTask(with: request) { [weak self] speechResult, error in
      guard let self else { return }
      if let speechResult {
        let text = speechResult.bestTranscription.formattedString
        self.latestTranscript = text
        if speechResult.isFinal {
          self.cleanupSpeechSession()
          self.emitSpeechEvent(["type": "final", "text": text])
          self.emitSpeechEvent(["type": "status", "state": "idle", "onDevice": self.activeSpeechOnDevice])
          return
        } else {
          self.emitSpeechEvent(["type": "partial", "text": text])
        }
      }

      if let error {
        let textSnapshot = self.latestTranscript
        let stopping = self.isStoppingSpeech
        self.cleanupSpeechSession()
        if stopping && !textSnapshot.isEmpty {
          self.emitSpeechEvent(["type": "final", "text": textSnapshot])
        } else if !stopping {
          self.emitSpeechEvent([
            "type": "error",
            "code": "RECOGNITION_FAILED",
            "message": "语音识别中断：\(error.localizedDescription)",
          ])
        }
        self.emitSpeechEvent(["type": "status", "state": "idle", "onDevice": self.activeSpeechOnDevice])
      }
    }

    emitSpeechEvent(["type": "status", "state": "listening", "onDevice": useOnDevice])
    result(["started": true, "onDevice": useOnDevice])
  }

  private func handleStopSpeechListening(result: @escaping FlutterResult) {
    isStoppingSpeech = true
    if let engine = audioEngine, engine.isRunning {
      engine.stop()
      engine.inputNode.removeTap(onBus: 0)
    }
    recognitionRequest?.endAudio()
    result(["stopped": true])

    // 兜底：若 1.2s 内未收到 isFinal，则把最新转写作为 final 发出并清理会话
    let snapshot = latestTranscript
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
      guard let self, self.recognitionTask != nil else { return }
      self.cleanupSpeechSession()
      if !snapshot.isEmpty {
        self.emitSpeechEvent(["type": "final", "text": snapshot])
      }
      self.emitSpeechEvent(["type": "status", "state": "idle", "onDevice": self.activeSpeechOnDevice])
    }
  }

  private func handleCancelSpeechListening(result: @escaping FlutterResult) {
    isStoppingSpeech = true
    latestTranscript = ""
    cleanupSpeechSession()
    emitSpeechEvent(["type": "status", "state": "idle", "onDevice": activeSpeechOnDevice])
    result(["cancelled": true])
  }

  private func cleanupSpeechSession() {
    if let engine = audioEngine {
      if engine.isRunning {
        engine.stop()
      }
      engine.inputNode.removeTap(onBus: 0)
    }
    recognitionRequest?.endAudio()
    recognitionRequest = nil
    recognitionTask?.cancel()
    recognitionTask = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func emitNormalizedAudioLevel(from buffer: AVAudioPCMBuffer) {
    let now = Date().timeIntervalSince1970
    guard now - lastSpeechLevelEmitAt >= 0.065 else { return }
    guard let channelData = buffer.floatChannelData?[0] else { return }
    let frameLen = Int(buffer.frameLength)
    guard frameLen > 0 else { return }

    var sumSq: Float = 0
    for i in 0..<frameLen {
      let s = channelData[i]
      sumSq += s * s
    }
    let rms = sqrt(sumSq / Float(frameLen))
    let db = 20.0 * log10(max(rms, 1e-6))
    // 将 -55dB ~ -8dB 线性映射到 0.0 ~ 1.0
    let normalized = max(0.0, min(1.0, (Double(db) + 55.0) / 47.0))
    lastSpeechLevelEmitAt = now
    emitSpeechEvent(["type": "level", "level": normalized])
  }

  // MARK: - M6b Reminders (iOS EventKit EKReminder)

  private func currentReminderPermissionString() -> String {
    let status = EKEventStore.authorizationStatus(for: .reminder)
    if #available(iOS 17.0, *) {
      switch status {
      case .fullAccess: return "granted"
      case .writeOnly, .denied: return "denied"
      case .restricted: return "restricted"
      case .notDetermined: return "notDetermined"
      @unknown default: return "denied"
      }
    } else {
      switch status {
      case .authorized: return "granted"
      case .denied: return "denied"
      case .restricted: return "restricted"
      case .notDetermined: return "notDetermined"
      @unknown default: return "denied"
      }
    }
  }

  private func requestReminderPermission(result: @escaping FlutterResult) {
    if #available(iOS 17.0, *) {
      eventStore.requestFullAccessToReminders { [weak self] _, _ in
        DispatchQueue.main.async {
          result(self?.currentReminderPermissionString() ?? "denied")
        }
      }
    } else {
      eventStore.requestAccess(to: .reminder) { [weak self] _, _ in
        DispatchQueue.main.async {
          result(self?.currentReminderPermissionString() ?? "denied")
        }
      }
    }
  }

  private func serializeReminder(_ reminder: EKReminder) -> [String: Any] {
    let iso = ISO8601DateFormatter()
    var dueIso = ""
    if let comps = reminder.dueDateComponents, let date = Calendar.current.date(from: comps) {
      dueIso = iso.string(from: date)
    }
    return [
      "id": reminder.calendarItemIdentifier,
      "title": reminder.title ?? "",
      "dueIso": dueIso,
      "isCompleted": reminder.isCompleted,
      "notes": reminder.notes ?? "",
      "listTitle": reminder.calendar?.title ?? "",
    ]
  }

  private func parseIsoDate(_ raw: String?) -> Date? {
    guard let raw, !raw.isEmpty else { return nil }
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = iso.date(from: raw) { return d }
    let basic = ISO8601DateFormatter()
    if let d = basic.date(from: raw) { return d }
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    for fmt in ["yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm"] {
      df.dateFormat = fmt
      if let d = df.date(from: raw) { return d }
    }
    return nil
  }

  private func handleListReminders(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard currentReminderPermissionString() == "granted" else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "未授予提醒事项权限", details: nil))
      return
    }
    let args = call.arguments as? [String: Any] ?? [:]
    let includeCompleted = (args["includeCompleted"] as? Bool) ?? false

    reminderQueue.async { [weak self] in
      guard let self else { return }
      let predicate = includeCompleted
        ? self.eventStore.predicateForReminders(in: nil)
        : self.eventStore.predicateForIncompleteReminders(
            withDueDateStarting: nil,
            ending: nil,
            calendars: nil
          )
      self.eventStore.fetchReminders(matching: predicate) { items in
        let list = (items ?? []).sorted { lhs, rhs in
          let lDate = lhs.dueDateComponents.flatMap { Calendar.current.date(from: $0) } ?? .distantFuture
          let rDate = rhs.dueDateComponents.flatMap { Calendar.current.date(from: $0) } ?? .distantFuture
          return lDate < rDate
        }.map { self.serializeReminder($0) }
        DispatchQueue.main.async {
          result(list)
        }
      }
    }
  }

  private func handleCreateReminder(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard currentReminderPermissionString() == "granted" else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "未授予提醒事项权限", details: nil))
      return
    }
    let args = call.arguments as? [String: Any] ?? [:]
    guard let title = args["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      result(FlutterError(code: "INVALID_ARGS", message: "提醒标题不能为空", details: nil))
      return
    }
    let dueIso = args["dueIso"] as? String
    let notes = args["notes"] as? String

    reminderQueue.async { [weak self] in
      guard let self else { return }
      let reminder = EKReminder(eventStore: self.eventStore)
      reminder.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
      reminder.notes = notes
      reminder.calendar = self.eventStore.defaultCalendarForNewReminders()
      if let dueDate = self.parseIsoDate(dueIso) {
        reminder.dueDateComponents = Calendar.current.dateComponents(
          [.year, .month, .day, .hour, .minute],
          from: dueDate
        )
        reminder.addAlarm(EKAlarm(absoluteDate: dueDate))
      }
      do {
        try self.eventStore.save(reminder, commit: true)
        let payload = self.serializeReminder(reminder)
        DispatchQueue.main.async {
          result(payload)
        }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "REMINDER_CREATE_FAILED", message: error.localizedDescription, details: nil))
        }
      }
    }
  }

  private func handleCompleteReminder(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard currentReminderPermissionString() == "granted" else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "未授予提醒事项权限", details: nil))
      return
    }
    let args = call.arguments as? [String: Any] ?? [:]
    guard let id = args["id"] as? String, !id.isEmpty else {
      result(FlutterError(code: "INVALID_ARGS", message: "缺少提醒 ID", details: nil))
      return
    }
    let completed = (args["completed"] as? Bool) ?? true

    reminderQueue.async { [weak self] in
      guard let self else { return }
      guard let item = self.eventStore.calendarItem(withIdentifier: id) as? EKReminder else {
        DispatchQueue.main.async {
          result(FlutterError(code: "NOT_FOUND", message: "未找到目标提醒事项", details: nil))
        }
        return
      }
      item.isCompleted = completed
      item.completionDate = completed ? Date() : nil
      do {
        try self.eventStore.save(item, commit: true)
        DispatchQueue.main.async { result(["updated": true]) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "REMINDER_UPDATE_FAILED", message: error.localizedDescription, details: nil))
        }
      }
    }
  }

  private func handleSnoozeReminder(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard currentReminderPermissionString() == "granted" else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "未授予提醒事项权限", details: nil))
      return
    }
    let args = call.arguments as? [String: Any] ?? [:]
    guard let id = args["id"] as? String, !id.isEmpty,
      let newDate = parseIsoDate(args["dueIso"] as? String)
    else {
      result(FlutterError(code: "INVALID_ARGS", message: "缺少顺延参数", details: nil))
      return
    }

    reminderQueue.async { [weak self] in
      guard let self else { return }
      guard let item = self.eventStore.calendarItem(withIdentifier: id) as? EKReminder else {
        DispatchQueue.main.async {
          result(FlutterError(code: "NOT_FOUND", message: "未找到目标提醒事项", details: nil))
        }
        return
      }
      item.dueDateComponents = Calendar.current.dateComponents(
        [.year, .month, .day, .hour, .minute],
        from: newDate
      )
      item.alarms?.forEach { item.removeAlarm($0) }
      item.addAlarm(EKAlarm(absoluteDate: newDate))
      do {
        try self.eventStore.save(item, commit: true)
        let payload = self.serializeReminder(item)
        DispatchQueue.main.async { result(payload) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "REMINDER_UPDATE_FAILED", message: error.localizedDescription, details: nil))
        }
      }
    }
  }

  private func handleDeleteReminder(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard currentReminderPermissionString() == "granted" else {
      result(FlutterError(code: "PERMISSION_DENIED", message: "未授予提醒事项权限", details: nil))
      return
    }
    let args = call.arguments as? [String: Any] ?? [:]
    guard let id = args["id"] as? String, !id.isEmpty else {
      result(FlutterError(code: "INVALID_ARGS", message: "缺少提醒 ID", details: nil))
      return
    }

    reminderQueue.async { [weak self] in
      guard let self else { return }
      guard let item = self.eventStore.calendarItem(withIdentifier: id) as? EKReminder else {
        DispatchQueue.main.async {
          result(FlutterError(code: "NOT_FOUND", message: "未找到目标提醒事项", details: nil))
        }
        return
      }
      do {
        try self.eventStore.remove(item, commit: true)
        DispatchQueue.main.async { result(["deleted": true]) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "REMINDER_DELETE_FAILED", message: error.localizedDescription, details: nil))
        }
      }
    }
  }
}

private final class DeepLinkStreamHandler: NSObject, FlutterStreamHandler {
  private var sink: FlutterEventSink?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  func emit(_ url: String) -> Bool {
    guard let sink else { return false }
    sink(url)
    return true
  }
}

#if canImport(AppIntents)
@available(iOS 16.0, *)
struct QuickVoiceCaptureIntent: AppIntent {
  static var title: LocalizedStringResource = "语音速记日程"
  static var description = IntentDescription("立即打开 PocketPilot 并启动实时语音速记。")
  static var openAppWhenRun: Bool = true

  @MainActor
  func perform() async throws -> some IntentResult {
    NativeActionPlugin.dispatchDeepLink("pocketpilot://voice")
    return .result()
  }
}

@available(iOS 16.0, *)
struct MorningBriefIntent: AppIntent {
  static var title: LocalizedStringResource = "今日排雷简报"
  static var description = IntentDescription("打开 PocketPilot 生成今日日程撞车、提醒与带伞简报。")
  static var openAppWhenRun: Bool = true

  @MainActor
  func perform() async throws -> some IntentResult {
    NativeActionPlugin.dispatchDeepLink("pocketpilot://brief")
    return .result()
  }
}

@available(iOS 16.0, *)
struct QuickCaptureTextIntent: AppIntent {
  static var title: LocalizedStringResource = "速记文本到 PocketPilot"
  static var description = IntentDescription("把从微信/浏览器复制或分享的文字一键送入 PocketPilot 拆解成日程与提醒。")
  static var openAppWhenRun: Bool = true

  @Parameter(title: "待解析文本")
  var text: String

  @MainActor
  func perform() async throws -> some IntentResult {
    let encoded = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
    NativeActionPlugin.dispatchDeepLink("pocketpilot://capture?text=\(encoded)")
    return .result()
  }
}

@available(iOS 16.0, *)
struct PocketPilotShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: QuickVoiceCaptureIntent(),
      phrases: [
        "用 \(.applicationName) 语音速记",
        "在 \(.applicationName) 里记日程",
      ],
      shortTitle: "语音速记",
      systemImageName: "mic.fill"
    )
    AppShortcut(
      intent: MorningBriefIntent(),
      phrases: [
        "用 \(.applicationName) 看今日简报",
        "打开 \(.applicationName) 排雷简报",
      ],
      shortTitle: "今日简报",
      systemImageName: "sun.max.fill"
    )
  }
}
#endif
