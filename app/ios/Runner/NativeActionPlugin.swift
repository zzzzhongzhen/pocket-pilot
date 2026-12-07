import EventKit
import Flutter
import UIKit

/// M4 原生行动力插件：
/// - M4a：iOS EventKit 日历权限管理与 CRUD（串行后台队列，回包统一切回主线程）
/// - M4d（预留扩展）：PHPicker + Apple Vision 100% 离线截图 OCR
final class NativeActionPlugin: NSObject, FlutterPlugin {
  private static let channelName = "com.pocketpilot/native_actions"

  private let eventStore = EKEventStore()
  private let calendarQueue = DispatchQueue(label: "com.pocketpilot.calendar", qos: .userInitiated)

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
}
