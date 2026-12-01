import AppKit
import UserNotifications

// A chat that finishes, or stops to ask, while the window is elsewhere.

/// Posts a local notification for a chat's attention event the user could
/// not see, and opens that chat when the notification is clicked. The
/// notification centre needs a bundle identifier, so test and harness builds,
/// which have none, never reach it.
final class ChatNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ChatNotifications()
    /// "Notify when a chat finishes or needs you" in Chat's settings; on unless turned off.
    static let defaultsKey = "chatNotifications"
    /// Brings the window to the chat a clicked notification names.
    var open: ((String) -> Void)?

    /// What the notification says under the chat's title.
    static func body(_ event: ChatAttention) -> String {
        switch event.kind {
        case .finished: return event.detail.isEmpty ? "Finished" : "Finished: " + event.detail
        case .failed: return event.detail.isEmpty ? "Failed" : "Failed: " + event.detail
        case .approval: return "Needs approval: " + event.detail
        case .question: return event.detail.isEmpty ? "Has a question for you" : event.detail
        }
    }

    func post(_ event: ChatAttention) {
        let enabled = UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool ?? true
        guard enabled, event.notify, Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // macOS asks the user the first time only; after that this just
        // reports the standing answer.
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = event.title.isEmpty ? "Chat" : event.title
            content.body = Self.body(event)
            content.sound = .default
            content.userInfo = ["chat": event.chat]
            // One notification per chat: its newest state replaces the last.
            center.add(UNNotificationRequest(identifier: event.chat, content: content, trigger: nil))
        }
    }

    /// The app can be active with the chat out of sight, so show it then too.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let chat = response.notification.request.content.userInfo["chat"] as? String
        DispatchQueue.main.async { [weak self] in
            if let chat { self?.open?(chat) }
            completionHandler()
        }
    }
}
