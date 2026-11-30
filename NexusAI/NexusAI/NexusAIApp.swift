import SwiftUI
import SwiftData
import UserNotifications

@main
struct NexusApp: App {
    @State private var settings = AppSettings.shared

    init() {
        UNUserNotificationCenter.current().delegate = ReminderNotificationDelegate.shared
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(settings)
                .environment(\.palette, settings.flavor.palette)
                .tint(settings.flavor.palette.accent)
                .preferredColorScheme(.dark)
                .onOpenURL { AppRouter.shared.handle(url: $0) }
        }
        .modelContainer(AppModelContainer.shared)
    }
}
