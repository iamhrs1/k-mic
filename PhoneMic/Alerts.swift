import UserNotifications

/// Notifications for what cannot be seen while the iPhone is locked. iOS shows them only while the app is not open.
enum Alerts {
    enum Kind: String, CaseIterable { case paused, blocked, stopped }

    static func ask() { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }

    static func show(_ kind: Kind, after seconds: Double = 0) {
        clear()
        let content = UNMutableNotificationContent()
        switch kind {
        case .paused:
            // Set up in advance: during a call iOS may stop the app altogether. Without a sound, as the call may still go on.
            content.title = "Microphone Interrupted"
            content.body = "If PhoneMic does not continue by itself, open the app."
            content.interruptionLevel = .passive
        case .blocked:
            content.title = "Microphone Interrupted"
            content.body = "Open PhoneMic to continue."
            content.sound = .default
        case .stopped:
            content.title = "Microphone Stopped"
            content.body = "The PC could not be reached for 10 minutes."
            content.sound = .default
        }
        let trigger = seconds > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false) : nil
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: kind.rawValue, content: content, trigger: trigger))
    }

    static func clear() {
        let all = Kind.allCases.map(\.rawValue), center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: all)
        center.removeDeliveredNotifications(withIdentifiers: all)
    }
}
