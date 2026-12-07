import EventKit
import Flutter
import PhotosUI
import UIKit
import Vision

/// M4 原生行动力插件：
/// - M4a：iOS EventKit 日历权限管理与 CRUD（串行后台队列，回包统一切回主线程）
/// - M4d：PHPicker 隐私单图选择 + Apple Vision 100% 离线中英文 OCR（原图字节永不出原生作用域）
final class NativeActionPlugin: NSObject, FlutterPlugin, PHPickerViewControllerDelegate {
  private static let channelName = "com.pocketpilot/native_actions"

  private let eventStore = EKEventStore()
  private let calendarQueue = DispatchQueue(label: "com.pocketpilot.calendar", qos: .userInitiated)
  private let ocrQueue = DispatchQueue(label: "com.pocketpilot.ocr", qos: .userInitiated)
  private var pendingOcrResult: FlutterResult?
  private var pendingOcrLanguages: [String] = ["zh-Hans", "zh-Hant", "en-US"]

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = NativeActionPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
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
      handlePickAndRecognizeText(call: call, result: result)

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

  private func handlePickAndRecognizeText(call: FlutterMethodCall, result: @escaping FlutterResult) {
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
      config.selectionLimit = 1
      config.filter = .images

      let picker = PHPickerViewController(configuration: config)
      picker.delegate = self
      self.pendingOcrResult = result
      presenter.present(picker, animated: true)
    }
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let callback = pendingOcrResult else { return }
    pendingOcrResult = nil

    guard let first = results.first else {
      callback([
        "cancelled": true,
        "text": "",
        "lineCount": 0,
        "confidence": 0.0,
      ])
      return
    }

    let provider = first.itemProvider
    guard provider.canLoadObject(ofClass: UIImage.self) else {
      callback(FlutterError(code: "OCR_FAILED", message: "所选项目不是可识别的图片", details: nil))
      return
    }

    let languages = pendingOcrLanguages
    provider.loadObject(ofClass: UIImage.self) { [weak self] object, error in
      guard let self = self else { return }
      if let error = error {
        DispatchQueue.main.async {
          callback(
            FlutterError(
              code: "OCR_FAILED",
              message: "读取图片失败：\(error.localizedDescription)",
              details: nil
            )
          )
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
        self.recognizeText(cgImage: cgImage, languages: languages, completion: callback)
      }
    }
  }

  private func recognizeText(
    cgImage: CGImage,
    languages: [String],
    completion: @escaping FlutterResult
  ) {
    let request = VNRecognizeTextRequest { req, error in
      if let error = error {
        DispatchQueue.main.async {
          completion(
            FlutterError(
              code: "OCR_FAILED",
              message: "离线 OCR 识别失败：\(error.localizedDescription)",
              details: nil
            )
          )
        }
        return
      }

      let rawObservations = (req.results as? [VNRecognizedTextObservation]) ?? []
      // 过滤 iPhone 截图最顶部状态栏（时间/信号/电量 y > 0.94）与底部指示条区域（y < 0.04），避免干扰日程提取
      let filtered = rawObservations.filter { obs in
        let midY = obs.boundingBox.origin.y + obs.boundingBox.size.height * 0.5
        return midY <= 0.94 && midY >= 0.04
      }
      let observations = filtered.isEmpty ? rawObservations : filtered
      // 按屏幕坐标从上到下（y 降序）、同行从左到右（x 升序）排序
      let sorted = observations.sorted { lhs, rhs in
        if abs(lhs.boundingBox.origin.y - rhs.boundingBox.origin.y) > 0.02 {
          return lhs.boundingBox.origin.y > rhs.boundingBox.origin.y
        }
        return lhs.boundingBox.origin.x < rhs.boundingBox.origin.x
      }

      var lines: [String] = []
      var confidenceSum: Float = 0
      for obs in sorted {
        if let candidate = obs.topCandidates(1).first {
          let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty {
            lines.append(trimmed)
            confidenceSum += candidate.confidence
          }
        }
      }

      let avgConfidence = lines.isEmpty ? 0.0 : Double(confidenceSum / Float(lines.count))
      DispatchQueue.main.async {
        completion([
          "cancelled": false,
          "text": lines.joined(separator: "\n"),
          "lineCount": lines.count,
          "confidence": avgConfidence,
        ])
      }
    }
    request.recognitionLevel = .accurate
    request.recognitionLanguages = languages
    request.usesLanguageCorrection = true

    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    do {
      try handler.perform([request])
    } catch {
      DispatchQueue.main.async {
        completion(
          FlutterError(
            code: "OCR_FAILED",
            message: "Vision 引擎执行异常：\(error.localizedDescription)",
            details: nil
          )
        )
      }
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
}
