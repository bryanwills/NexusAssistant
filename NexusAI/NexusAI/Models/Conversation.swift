import Foundation
import SwiftData

@Model
final class Conversation {
    var id: UUID = UUID()
    var title: String = "New chat"
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var model: String = ""
    var isPinned: Bool = false
    /// ID from a Claude or ChatGPT export, so re-importing updates this chat instead of duplicating it.
    var sourceID: String? = nil
    /// The export's own last-updated time for this chat when it was imported.
    var sourceUpdatedAt: Date? = nil
    @Relationship(deleteRule: .cascade, inverse: \Message.conversation) var messages: [Message] = []

    init(title: String = "New chat", model: String) {
        self.title = title
        self.model = model
    }

    var sortedMessages: [Message] {
        messages.sorted { $0.createdAt < $1.createdAt }
    }
}
