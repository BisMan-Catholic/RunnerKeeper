import Foundation
import Observation
import UserNotifications

/// Posts notifications when a runner goes offline, is restarted, comes back or needs attention.
@MainActor
@Observable
final class Notifier {
    static let shared = Notifier()

    /// False when the person turned Runner Keeper's notifications off in System Settings.
    private(set) var isAllowed = true

    @ObservationIgnored private let delegate = Delegate()
    private var center: UNUserNotificationCenter { .current() }

    private init() {}

    func start() {
        center.delegate = delegate
        if AppSettings.shared.notify { requestAuthorization() }
    }

    func requestAuthorization() {
        Task {
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            isAllowed = granted
        }
    }

    /// Shows a notification, replacing any earlier one about the same runner.
    /// An urgent one, for something only the person can fix, plays a sound.
    func post(about id: String, title: String, body: String? = nil, urgent: Bool = false) {
        guard AppSettings.shared.notify else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        if let body { content.body = body }
        if urgent { content.sound = .default }
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    private final class Delegate: NSObject, UNUserNotificationCenterDelegate {
        func userNotificationCenter(
            _ center: UNUserNotificationCenter,
            willPresent notification: UNNotification
        ) async -> UNNotificationPresentationOptions {
            [.banner, .sound]
        }
    }
}
