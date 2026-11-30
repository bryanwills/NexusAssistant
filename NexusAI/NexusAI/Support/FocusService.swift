import Foundation
import SwiftData
import UserNotifications

enum FocusService {
    // MARK: - Session CRUD

    @MainActor
    static func activeSession(context: ModelContext) -> FocusSession? {
        let descriptor = FetchDescriptor<FocusSession>(
            predicate: #Predicate { $0.endedAt == nil },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        return (try? context.fetch(descriptor))?.first
    }

    @MainActor
    static func start(subject: String, budgetMinutes: Int, context: ModelContext) async -> FocusSession? {
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, budgetMinutes > 0 else { return nil }
        if let active = activeSession(context: context) {
            await stop(session: active, context: context)
        }
        let session = FocusSession(subject: trimmed, budgetMinutes: budgetMinutes)
        context.insert(session)
        try? context.save()
        await scheduleMilestones(for: session)
        await postFocus(action: "start", session: session)
        return session
    }

    @MainActor
    static func stop(session: FocusSession? = nil, context: ModelContext) async {
        let target = session ?? activeSession(context: context)
        guard let target, target.endedAt == nil else { return }
        target.endedAt = Date()
        try? context.save()
        cancelMilestones(for: target)
        await postFocus(action: "stop", session: target)
        await TimeChimeService.refreshIfEnabled()
    }

    @MainActor
    static func extendActive(by minutes: Int = 15, context: ModelContext) async {
        guard let session = activeSession(context: context) else { return }
        session.budgetMinutes += minutes
        try? context.save()
        await scheduleMilestones(for: session)
    }

    @MainActor
    static func todayMinutesBySubject(context: ModelContext) -> [(subject: String, minutes: Int)] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        guard let end = cal.date(byAdding: .day, value: 1, to: start) else { return [] }
        let descriptor = FetchDescriptor<FocusSession>(
            predicate: #Predicate { $0.startedAt >= start && $0.startedAt < end }
        )
        let sessions = (try? context.fetch(descriptor)) ?? []
        var totals: [String: Int] = [:]
        for session in sessions {
            let endTime = session.endedAt ?? Date()
            let mins = max(0, Int(endTime.timeIntervalSince(session.startedAt) / 60))
            totals[session.subject, default: 0] += mins
        }
        return totals.map { ($0.key, $0.value) }.sorted { $0.minutes > $1.minutes }
    }

    // MARK: - Dashboard

    static func postFocus(action: String, session: FocusSession) async {
        guard let base = AppSettings.shared.dashboardBaseURL else { return }
        let url = base.appendingPathComponent("api/focus")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "action": action,
            "source": "nexus",
        ]
        if action == "start" {
            body["subject"] = session.subject
            body["budget_min"] = session.budgetMinutes
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: request)
    }

    // MARK: - Notifications

    private static func milestoneIDs(for session: FocusSession) -> [String] {
        let base = session.id.uuidString
        return [
            "nexus-focus-\(base)-50",
            "nexus-focus-\(base)-90",
            "nexus-focus-\(base)-100",
        ]
    }

    private static func overrunPrefix(for session: FocusSession) -> String {
        "nexus-focus-\(session.id.uuidString)-over-"
    }

    static func cancelMilestones(for session: FocusSession) {
        var ids = milestoneIDs(for: session)
        ids.append(overrunPrefix(for: session) + "0")
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
            let prefix = overrunPrefix(for: session)
            let overrun = requests.map(\.identifier).filter { $0.hasPrefix(prefix) }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: overrun)
        }
    }

    static func scheduleMilestones(for session: FocusSession) async {
        _ = await CareService.requestAuthorizationIfNeeded()
        cancelMilestones(for: session)
        let budget = TimeInterval(session.budgetMinutes * 60)
        let milestones: [(String, Double, String)] = [
            ("50", 0.5, "Halfway through your \(session.budgetMinutes) minute plan on \(session.subject)."),
            ("90", 0.9, "Almost there on \(session.subject). About \(Int(Double(session.budgetMinutes) * 0.1)) minutes left."),
            ("100", 1.0, "You planned \(session.budgetMinutes) minutes on \(session.subject). Want to wrap up?"),
        ]
        for (tag, fraction, body) in milestones {
            let fire = session.startedAt.addingTimeInterval(budget * fraction)
            guard fire > Date() else { continue }
            await scheduleFocusNotification(
                id: "nexus-focus-\(session.id.uuidString)-\(tag)",
                session: session,
                fire: fire,
                title: "Focus check-in",
                body: body
            )
        }
        let overrun = session.startedAt.addingTimeInterval(budget + 15 * 60)
        if overrun > Date() {
            let elapsed = Int(Date().timeIntervalSince(session.startedAt) / 60)
            let body = overrunBody(subject: session.subject, budget: session.budgetMinutes, elapsed: max(session.budgetMinutes + 15, elapsed))
            await scheduleFocusNotification(
                id: overrunPrefix(for: session) + "0",
                session: session,
                fire: overrun,
                title: "Focus gentle nudge",
                body: body,
                isOverrun: true
            )
        }
    }

    private static func overrunBody(subject: String, budget: Int, elapsed: Int) -> String {
        "You planned \(budget) minutes on \(subject). It's been \(elapsed). Want to wrap up or extend 15?"
    }

    private static func scheduleFocusNotification(
        id: String,
        session: FocusSession,
        fire: Date,
        title: String,
        body: String,
        isOverrun: Bool = false
    ) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = SupportNotificationIDs.focusCategory
        content.sound = .default
        content.userInfo = [
            "kind": SupportNotificationKind.focus,
            "sessionID": session.id.uuidString,
            "isOverrun": isOverrun,
        ]
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        try? await UNUserNotificationCenter.current().add(request)
    }

    @MainActor
    static func handleOverrunTick(session: FocusSession) async {
        guard session.endedAt == nil else { return }
        let elapsed = session.elapsedMinutes
        let body = overrunBody(subject: session.subject, budget: session.budgetMinutes, elapsed: elapsed)
        let fire = Date().addingTimeInterval(15 * 60)
        let stamp = Int(fire.timeIntervalSince1970)
        await scheduleFocusNotification(
            id: overrunPrefix(for: session) + "\(stamp)",
            session: session,
            fire: fire,
            title: "Focus gentle nudge",
            body: body,
            isOverrun: true
        )
    }

    static func wellbeingLine(session: FocusSession?) -> String? {
        guard let session else { return nil }
        let elapsed = session.elapsedMinutes
        return "Active focus: \"\(session.subject)\" for \(elapsed) of \(session.budgetMinutes) planned minutes."
    }
}