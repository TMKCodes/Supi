import Cocoa
import FlutterMacOS
import UserNotifications

class MainFlutterWindow: NSWindow {
  private(set) var desk: Desk?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    self.title = "Supi"
    self.setContentSize(NSSize(width: 480, height: 800))
    self.center()
    // Closing only hides it, see AppDelegate.
    self.isReleasedWhenClosed = false

    RegisterGeneratedPlugins(registry: flutterViewController)
    desk = Desk(window: self, messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }
}

/// The Mac side of lib/platform.dart, lib/notify.dart and lib/desk.dart:
/// notifications, and what closing the window means.
class Desk: NSObject, UNUserNotificationCenterDelegate {
  private(set) var background = false
  private weak var window: NSWindow?
  private let channel: FlutterMethodChannel
  private let center = UNUserNotificationCenter.current()

  init(window: NSWindow, messenger: FlutterBinaryMessenger) {
    self.window = window
    channel = FlutterMethodChannel(name: "burrow/system", binaryMessenger: messenger)
    super.init()
    center.delegate = self
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: FlutterResult) {
    switch call.method {
    case "secure":
      window?.sharingType = call.arguments as? Bool ?? true ? .none : .readOnly
    case "background":
      background = call.arguments as? Bool ?? false
      if background {
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
      } else if window?.isVisible == false, window?.isMiniaturized == false {
        window?.orderFront(nil)
      }
    case "post":
      guard let m = call.arguments as? [String: String], let id = m["id"] else { break }
      let content = UNMutableNotificationContent()
      content.title = m["title"] ?? ""
      content.body = m["text"] ?? ""
      content.sound = .default
      center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    case "cancel":
      guard let id = call.arguments as? String else { break }
      center.removeDeliveredNotifications(withIdentifiers: [id])
    case "show":
      show()
    case "quit":
      DispatchQueue.main.async { NSApp.terminate(nil) }
    default:
      result(FlutterMethodNotImplemented)
      return
    }
    result(nil)
  }

  private func show() {
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let id = response.notification.request.identifier
    DispatchQueue.main.async {
      self.show()
      self.channel.invokeMethod("open", arguments: id)
      completionHandler()
    }
  }
}
