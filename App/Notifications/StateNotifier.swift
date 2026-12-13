import Foundation
import UserNotifications

/// System notifications: vanish/appear confirmations and error messages.
///
/// Ghosted is a menu-bar app and the user is usually in another app (the call), so a banner is the
/// only feedback that a shortcut, snap or gesture worked. The delegate keeps banners showing while
/// Ghosted itself is frontmost (menu or window open), where macOS would otherwise drop them.
final class StateNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// One slot: a new state replaces the previous banner instead of piling up in Notification Center.
    private static let stateID = "com.vanishcam.Vanish.state"

    private let center = UNUserNotificationCenter.current()

    override init() {
        super.init()
        center.delegate = self
    }

    func requestAuthorization(_ done: ((Bool) -> Void)? = nil) {
        center.requestAuthorization(options: [.alert]) { granted, _ in done?(granted) }
    }

    func post(hidden: Bool) {
        let content = UNMutableNotificationContent()
        content.title = Brand.name
        content.body = hidden
            ? String(localized: "You vanished — the call no longer sees you.")
            : String(localized: "You’re back on camera.")
        // Silent on purpose: a sound could be picked up by the microphone during a call.
        content.interruptionLevel = .active
        send(content, id: Self.stateID)
    }

    func post(message: String) {
        let content = UNMutableNotificationContent()
        content.title = Brand.name
        content.body = message
        send(content, id: UUID().uuidString)
    }

    private func send(_ content: UNNotificationContent, id: String) {
        requestAuthorization { [center] granted in
            guard granted else { return }
            center.removeDeliveredNotifications(withIdentifiers: [id])
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
