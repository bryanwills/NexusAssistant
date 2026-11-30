import Foundation
import SwiftData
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
        content.userInfo = ["kind": SupportNotificationKind.task]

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
        let userInfo = response.notification.request.content.userInfo
        let kind = userInfo["kind"] as? String
        let action = response.actionIdentifier

        if kind == SupportNotificationKind.care {
            await handleCareResponse(action: action, userInfo: userInfo)
            return
        }
        if kind == SupportNotificationKind.focus {
            await handleFocusResponse(action: action, userInfo: userInfo)
            return
        }
        if kind == SupportNotificationKind.chime {
            return
        }

        if action == UNNotificationDefaultActionIdentifier {
            if kind == SupportNotificationKind.task {
                await MainActor.run { AppRouter.shared.pendingAction = .openTasks }
            }
        } else if kind == SupportNotificationKind.task || kind == nil {
            await MainActor.run { AppRouter.shared.pendingAction = .openTasks }
        }
    }

    @MainActor
    private func handleCareResponse(action: String, userInfo: [AnyHashable: Any]) async {
        guard let raw = userInfo["careType"] as? String, let type = CareType.from(raw) else {
            if action == UNNotificationDefaultActionIdentifier {
                AppRouter.shared.pendingAction = .openToday
            }
            return
        }
        let context = AppModelContainer.shared.mainContext
        switch action {
        case SupportNotificationIDs.careDone:
            CareService.log(type: type, source: "nexus", context: context)
        case SupportNotificationIDs.careSnooze:
            await CareService.snooze(type: type)
        case UNNotificationDefaultActionIdentifier:
            AppRouter.shared.pendingAction = .openToday
        default:
            break
        }
    }

    @MainActor
    private func handleFocusResponse(action: String, userInfo: [AnyHashable: Any]) async {
        let context = AppModelContainer.shared.mainContext
        switch action {
        case SupportNotificationIDs.focusExtend:
            await FocusService.extendActive(context: context)
        case SupportNotificationIDs.focusStop:
            await FocusService.stop(context: context)
            await TimeChimeService.refreshIfEnabled()
        case UNNotificationDefaultActionIdentifier:
            AppRouter.shared.pendingAction = .openToday
        default:
            let isOverrun = userInfo["isOverrun"] as? Bool ?? false
            if isOverrun,
               let idStr = userInfo["sessionID"] as? String,
               let id = UUID(uuidString: idStr),
               let sessions = try? context.fetch(FetchDescriptor<FocusSession>()),
               let session = sessions.first(where: { $0.id == id }) {
                await FocusService.handleOverrunTick(session: session)
            }
        }
    }
}