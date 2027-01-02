import Foundation
import UserNotifications

/// Central gate for user-facing TidalDrift notifications honoring
/// `AppSettings.showNotifications`.
enum NotificationGate {
    /// Returns whether notifications should be delivered for the given settings.
    static func shouldDeliver(settings: AppSettings) -> Bool {
        settings.showNotifications
    }

    /// Foreground presentation options for `UNUserNotificationCenterDelegate`.
    static func foregroundPresentationOptions(
        settings: AppSettings
    ) -> UNNotificationPresentationOptions {
        shouldDeliver(settings: settings) ? [.banner, .list, .sound] : []
    }

    /// Posts `request` only when `showNotifications` is enabled.
    @discardableResult
    static func post(
        _ request: UNNotificationRequest,
        isEnabled: () -> Bool = { AppState.shared.settings.showNotifications },
        deliver: (UNNotificationRequest, ((Error?) -> Void)?) -> Void = { req, handler in
            UNUserNotificationCenter.current().add(req, withCompletionHandler: handler)
        },
        completion: ((Error?) -> Void)? = nil
    ) -> Bool {
        guard isEnabled() else {
            completion?(nil)
            return false
        }
        deliver(request, completion)
        return true
    }
}
