import Foundation
import UserNotifications

enum TaskReminderScheduler {
    static func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    /// Assigns the notification ID immediately and finishes scheduling in the background, so callers
    /// (like the model's tool loop) never wait on the system permission prompt.
    static func schedule(_ task: TaskItem) async {
        cancel(task)
        guard let due = task.dueDate, due > Date(), !task.isCompleted else { return }

        let content = UNMutableNotificationContent()
        content.title = "Task due"
        content.body = task.title
        if !task.notes.isEmpty { content.subtitle = task.notes }
        content.sound = .default

        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute],
            from: due
        )
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        let id = UUID().uuidString
        task.notificationID = id
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)

        Task {
            // Prompts only the first time; later calls return the stored decision.
            guard await requestAuthorization() else { return }
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    static func cancel(_ task: TaskItem) {
        guard let id = task.notificationID else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
        task.notificationID = nil
    }
}
/// Shows task reminders as banners even while Nexus is in the foreground.
final class ReminderNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ReminderNotificationDelegate()

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run { AppRouter.shared.pendingAction = .openTasks }
    }
}
