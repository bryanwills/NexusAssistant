import AppIntents

/// Registers Siri phrases and Shortcuts for Nexus.
struct NexusShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartConversationIntent(),
            phrases: [
                "Talk to \(.applicationName)",
                "Start a conversation with \(.applicationName)",
                "Hey \(.applicationName)",
            ],
            shortTitle: "Talk to Nexus",
            systemImageName: "waveform.circle.fill"
        )
        AppShortcut(
            intent: AskNexusIntent(),
            phrases: [
                "Ask \(.applicationName)",
            ],
            shortTitle: "Ask Nexus",
            systemImageName: "bubble.left.and.bubble.right.fill"
        )
        AppShortcut(
            intent: AddTaskIntent(),
            phrases: [
                "Add a task in \(.applicationName)",
            ],
            shortTitle: "Add Task",
            systemImageName: "checklist"
        )
    }
}