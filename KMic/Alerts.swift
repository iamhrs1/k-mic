import UserNotifications

/// Notifications for what cannot be seen while the iPhone is locked. iOS shows them only while the app is not open.
enum Alerts {
    enum Kind: String, CaseIterable { case unavailable, paused, blocked, closed, stopped }

    /// The switch in the settings.
    static var on: Bool { UserDefaults.standard.object(forKey: "alerts") as? Bool ?? true }

    static func ask() { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }

    static func text(_ kind: Kind) -> (title: String, body: String) {
        switch kind {
        case .unavailable: ("PC Unavailable", "Your PC is not receiving audio. Reconnecting automatically.")
        case .paused: ("Microphone Interrupted", "A call or the system is using the microphone. Open the app if audio does not resume.")
        case .blocked: ("Microphone Interrupted", "Open the app to resume audio.")
        case .closed: ("Microphone Stopped", "The app was closed. Open it to resume.")
        case .stopped: ("Microphone Stopped", "Your PC was unavailable for 10 minutes. Open the app to resume.")
        }
    }

    /// Setting up the same kind again replaces the earlier one. `done` runs on any thread.
    static func show(_ kind: Kind, after seconds: Double = 0, done: (() -> Void)? = nil) {
        guard on else { done?(); return }
        let content = UNMutableNotificationContent(), text = text(kind)
        content.title = text.title
        content.body = text.body
        // During a call without a sound, as the call may still go on.
        if kind == .paused { content.interruptionLevel = .passive } else { content.sound = .default }
        let trigger = seconds > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false) : nil
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: kind.rawValue, content: content, trigger: trigger)) { _ in done?() }
    }

    static func clear(_ kinds: [Kind] = Kind.allCases) {
        let all = kinds.map(\.rawValue), center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: all)
        center.removeDeliveredNotifications(withIdentifiers: all)
    }
}
