import Foundation
import SwiftData
import SwiftUI
import UserNotifications

struct CareDueItem: Sendable {
    let type: CareType
    let minutesOverdue: Int
    let message: String
}

enum CareService {
    private static func reminderID(for type: CareType) -> String { "nexus-care-\(type.rawValue)" }

    // MARK: - Logging

    @MainActor
    static func log(
        type: CareType,
        at: Date = Date(),
        source: String = "nexus",
        context: ModelContext
    ) {
        let event = CareEvent(type: type, at: at, source: source)
        context.insert(event)
        try? context.save()

        if AppSettings.shared.syncCareToDashboard {
            Task { await postCare(type: type, at: at, source: source) }
        }
        Task { await rescheduleReminder(for: type, context: context) }
    }

    // MARK: - Status

    @MainActor
    static func lastEvent(for type: CareType, context: ModelContext) -> CareEvent? {
        let raw = type.rawValue
        var descriptor = FetchDescriptor<CareEvent>(
            predicate: #Predicate { $0.typeRaw == raw },
            sortBy: [SortDescriptor(\.at, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    @MainActor
    static func lastPerType(context: ModelContext) -> [CareType: Date] {
        var result: [CareType: Date] = [:]
        for type in CareType.allCases {
            if let at = lastEvent(for: type, context: context)?.at {
                result[type] = at
            }
        }
        return result
    }

    @MainActor
    static func dueItems(settings: AppSettings = .shared, context: ModelContext, now: Date = Date()) -> [CareDueItem] {
        guard settings.careRemindersEnabled else { return [] }
        if QuietHours.isQuiet(now: now, quietStart: settings.quietStart, quietEnd: settings.quietEnd) {
            return []
        }
        var due: [CareDueItem] = []
        for type in CareType.allCases {
            let interval = type.intervalMinutes(settings: settings)
            let last = lastEvent(for: type, context: context)?.at
            let elapsed: Int
            if let last {
                elapsed = Int(now.timeIntervalSince(last) / 60)
            } else {
                elapsed = interval + 1
            }
            if elapsed >= interval {
                let overdue = elapsed - interval
                let msg = gentleDueMessage(type: type, overdueMinutes: overdue)
                due.append(CareDueItem(type: type, minutesOverdue: overdue, message: msg))
            }
        }
        return due
    }

    static func gentleDueMessage(type: CareType, overdueMinutes: Int) -> String {
        let base: String
        switch type {
        case .water: base = "A sip of water might help."
        case .food: base = "Something to eat when you are ready."
        case .bathroom: base = "A quick bathroom break."
        case .break: base = "A short pause can reset your focus."
        case .meds: base = "Time for meds, if that applies today."
        }
        if overdueMinutes > 30 {
            return base + " No rush."
        }
        return base
    }

    static func relativeAge(since date: Date?, now: Date = Date()) -> String {
        guard let date else { return "Not yet" }
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "Just now" }
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        let rem = minutes % 60
        if rem == 0 { return "\(hours)h ago" }
        return "\(hours)h \(rem)m ago"
    }

    static func statusColor(minutesSince: Int?, interval: Int, palette: Palette) -> (color: Color, label: String) {
        guard let minutesSince else {
            return (palette.overlay1, "unknown")
        }
        let ratio = Double(minutesSince) / Double(max(interval, 1))
        if ratio < 0.6 { return (palette.green, "ok") }
        if ratio < 1.0 { return (palette.yellow, "soon") }
        if ratio < 1.5 { return (palette.peach, "due") }
        return (palette.red, "overdue")
    }

    // MARK: - Dashboard sync

    static func postCare(type: CareType, at: Date, source: String) async {
        guard let base = AppSettings.shared.dashboardBaseURL else {
            CareSyncQueue.enqueue(PendingCarePayload(type: type.rawValue, at: at, source: source))
            return
        }
        let url = base.appendingPathComponent("api/care")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "type": type.rawValue,
            "at": DashboardClient.isoUTC(at),
            "source": source,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            CareSyncQueue.removeMatching(type: type.rawValue, at: at)
        } catch {
            CareSyncQueue.enqueue(PendingCarePayload(type: type.rawValue, at: at, source: source))
        }
    }

    static func flushSyncQueue() async {
        let pending = CareSyncQueue.load()
        guard !pending.isEmpty else { return }
        for item in pending {
            guard let type = CareType.from(item.type) else { continue }
            await postCare(type: type, at: item.at, source: item.source)
        }
    }

    // MARK: - Notifications

    static func requestAuthorizationIfNeeded() async -> Bool {
        await TaskReminderScheduler.requestAuthorization()
    }

    @MainActor
    static func rescheduleAllReminders(context: ModelContext) async {
        guard AppSettings.shared.careRemindersEnabled else {
            cancelAllReminders()
            return
        }
        _ = await requestAuthorizationIfNeeded()
        for type in CareType.allCases {
            await rescheduleReminder(for: type, context: context)
        }
    }

    static func cancelAllReminders() {
        let ids = CareType.allCases.map { reminderID(for: $0) }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    @MainActor
    static func rescheduleReminder(for type: CareType, context: ModelContext) async {
        guard AppSettings.shared.careRemindersEnabled else { return }
        let settings = AppSettings.shared
        let id = reminderID(for: type)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])

        let interval = type.intervalMinutes(settings: settings)
        let last = lastEvent(for: type, context: context)?.at ?? Date.distantPast
        var fire = last.addingTimeInterval(TimeInterval(interval * 60))
        fire = QuietHours.nextWakingDate(after: fire, quietStart: settings.quietStart, quietEnd: settings.quietEnd)
        if fire <= Date() {
            fire = QuietHours.nextWakingDate(after: Date().addingTimeInterval(60), quietStart: settings.quietStart, quietEnd: settings.quietEnd)
        }

        let content = UNMutableNotificationContent()
        content.title = type.label
        content.body = gentleDueMessage(type: type, overdueMinutes: 0)
        content.categoryIdentifier = SupportNotificationIDs.careCategory
        content.sound = .default
        content.userInfo = [
            "kind": SupportNotificationKind.care,
            "careType": type.rawValue,
        ]

        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        try? await UNUserNotificationCenter.current().add(request)
    }

    static func snooze(type: CareType, minutes: Int = 15) async {
        let id = reminderID(for: type) + "-snooze"
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
        let content = UNMutableNotificationContent()
        content.title = type.label
        content.body = gentleDueMessage(type: type, overdueMinutes: 0)
        content.categoryIdentifier = SupportNotificationIDs.careCategory
        content.sound = .default
        content.userInfo = [
            "kind": SupportNotificationKind.care,
            "careType": type.rawValue,
        ]
        let fire = Date().addingTimeInterval(TimeInterval(minutes * 60))
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        try? await UNUserNotificationCenter.current().add(request)
    }
}