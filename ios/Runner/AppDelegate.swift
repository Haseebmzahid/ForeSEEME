import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate {
  private struct ActionKey: Equatable {
    let id: Int
    let action: String
    let payload: String
  }

  private var deliveries: [(ActionKey, Int64)] = []
  private let deliveriesLock = NSLock()
  private var openedInboxNotifications: [[String: Any]] = []

  private func inboxNotification(_ notification: UNNotification) -> [String: Any]? {
    let request = notification.request
    guard let id = Int(request.identifier), id < 0,
          let payload = request.content.userInfo["payload"] as? String else { return nil }
    return [
      "id": id,
      "postedAt": Int64(notification.date.timeIntervalSince1970 * 1000),
      "title": request.content.title,
      "body": request.content.body,
      "payload": payload,
    ]
  }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    UNUserNotificationCenter.current().delegate = self
    if let registrar = registrar(forPlugin: "MedicationDelivery") {
      registerDeliveryChannel(registrar.messenger())
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func registerDeliveryChannel(_ messenger: FlutterBinaryMessenger) {
    let deliveryChannel = FlutterMethodChannel(
      name: "fyp_foreseeme/medication_delivery",
      binaryMessenger: messenger
    )
    deliveryChannel.setMethodCallHandler { [weak self] call, result in
      if call.method == "deliveredNotifications" {
        UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
          DispatchQueue.main.async {
            guard let self = self else {
              result([])
              return
            }
            self.deliveriesLock.lock()
            let opened = self.openedInboxNotifications
            self.deliveriesLock.unlock()
            result(notifications.compactMap(self.inboxNotification) + opened)
          }
        }
        return
      }
      guard call.method == "deliveryTime" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let args = call.arguments as? [String: Any],
            let id = args["id"] as? Int,
            let action = args["action"] as? String,
            let payload = args["payload"] as? String else {
        result(nil)
        return
      }
      let key = ActionKey(id: id, action: action, payload: payload)
      result(self?.deliveryTime(for: key))
    }
  }

  private func deliveryTime(for key: ActionKey) -> Int64? {
    deliveriesLock.lock()
    defer { deliveriesLock.unlock() }
    return deliveries.last { $0.0 == key }?.1
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let notification = response.notification
    let request = notification.request
    if var item = inboxNotification(notification) {
      item["opened"] = true
      deliveriesLock.lock()
      openedInboxNotifications.append(item)
      if openedInboxNotifications.count > 32 { openedInboxNotifications.removeFirst() }
      deliveriesLock.unlock()
    }
    if response.actionIdentifier.hasPrefix("medication."),
       let id = Int(request.identifier),
       let payload = request.content.userInfo["payload"] as? String {
      let key = ActionKey(id: id, action: response.actionIdentifier, payload: payload)
      deliveriesLock.lock()
      deliveries.append((key, Int64(notification.date.timeIntervalSince1970 * 1000)))
      if deliveries.count > 32 { deliveries.removeFirst() }
      deliveriesLock.unlock()
    }
    super.userNotificationCenter(center, didReceive: response,
                                 withCompletionHandler: completionHandler)
  }
}
