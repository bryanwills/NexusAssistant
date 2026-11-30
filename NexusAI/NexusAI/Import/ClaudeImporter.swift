import Foundation
import SwiftData

// MARK: - Summary and options

nonisolated struct ImportSummary: Sendable {
    var conversationsImported = 0
    var conversationsUpdated = 0
    var conversationsSkipped = 0
    var messagesImported = 0
    var memoriesImported = 0
    var skillsImported = 0
    /// Export files that were read, by display name.
    var filesRead: [String] = []
    /// Problems that didn't stop the import, in plain words.
    var warnings: [String] = []
    var sources: Set<ExportKind> = []

    var nothingChanged: Bool {
        conversationsImported == 0 && conversationsUpdated == 0 && memoriesImported == 0 && skillsImported == 0
    }
}

nonisolated struct ImportOptions: Sendable {
    var importMemories = true
    var importProjectsAsSkills = false
}

// MARK: - ClaudeImporter

/// Imports Claude (and ChatGPT) data exports into Nexus.
///
/// Accepts any mix of zip parts, loose JSON files and unzipped folders. conversations.json is streamed one chat at
/// a time, so a several-hundred-MB export doesn't have to fit in memory. Re-importing updates chats that changed
/// and skips ones that didn't.
nonisolated struct ClaudeImporter: Sendable {
    /// Conversation IDs imported before, kept so a chat the user deleted isn't brought back by a later import.
    private static let importedIDsKey = "claudeImportedConversationIDs"
    private static let batchSize = 25

    @MainActor
    static func importExport(
        from urls: [URL],
        into context: ModelContext,
        options: ImportOptions,
        progress: @escaping @MainActor (Double, String) -> Void
    ) async throws -> ImportSummary {
        progress(0, "Opening export…")

        let located = try await Task.detached(priority: .userInitiated) {
            try ExportLocator.locate(urls)
        }.value
        defer { located.cleanup() }

        guard !located.isEmpty else {
            throw ExportImportError.nothingFound(filesSeen: located.filesSeen)
        }

        var summary = ImportSummary()
        summary.filesRead = located.labels
        var firstError: Error?

        // Conversations, streamed in batches.
        var index = ImportIndex(context: context, previouslyImported: loadImportedIDs())
        let totalBytes = Double(max(located.conversations.reduce(0) { $0 + max($1.size, 1) }, 1))
        var bytesDone = 0.0

        for file in located.conversations {
            progress(bytesDone / totalBytes * 0.85, "Reading \(file.label)…")
            do {
                let reader = try await Task.detached(priority: .userInitiated) {
                    try ConversationReader(url: file.url, fileLabel: file.label)
                }.value

                let size = batchSize
                while true {
                    let batch = try await Task.detached(priority: .userInitiated) {
                        try reader.nextBatch(maxCount: size)
                    }.value
                    if batch.isEmpty { break }

                    for conversation in batch {
                        index.apply(conversation, into: context, summary: &summary)
                    }
                    try? context.save()

                    let done = (bytesDone + reader.fractionRead * Double(max(file.size, 1))) / totalBytes
                    let count = summary.conversationsImported + summary.conversationsUpdated
                    progress(done * 0.85, "Saved \(count) chats…")
                    await Task.yield()
                }

                summary.sources.formUnion(reader.kindsSeen)
                if reader.unrecognizedCount > 0 {
                    summary.warnings.append("Skipped \(reader.unrecognizedCount) entries in \(file.label) that weren't chats.")
                }
            } catch {
                firstError = firstError ?? error
                summary.warnings.append(error.localizedDescription)
            }
            bytesDone += Double(max(file.size, 1))
        }
        persistImportedIDs(index.importedIDs)

        // Memories.
        if options.importMemories, !located.memories.isEmpty {
            progress(0.88, "Adding memories…")
            let memoryFiles = located.memories
            let facts = await Task.detached(priority: .userInitiated) {
                ExportParser.dedupe(memoryFiles.flatMap { file in
                    (try? Data(contentsOf: file.url, options: [.mappedIfSafe])).map(ExportParser.memories(from:)) ?? []
                })
            }.value
            summary.memoriesImported = saveMemories(facts, into: context)
        }

        // Projects as skills.
        if options.importProjectsAsSkills, !located.projects.isEmpty {
            progress(0.94, "Adding projects as skills…")
            let projectFiles = located.projects
            let projects = await Task.detached(priority: .userInitiated) {
                projectFiles.flatMap { file in
                    (try? Data(contentsOf: file.url, options: [.mappedIfSafe])).map(ExportParser.projects(from:)) ?? []
                }
            }.value
            summary.skillsImported = saveSkills(projects, into: context)
        }

        try? context.save()
        progress(1, "")

        // Nothing at all came in and something failed: show the failure rather than an empty summary.
        if summary.nothingChanged, summary.conversationsSkipped == 0, let firstError {
            throw firstError
        }
        return summary
    }

    // MARK: - Memories and skills

    @MainActor
    private static func saveMemories(_ facts: [String], into context: ModelContext) -> Int {
        var existing = Set(((try? context.fetch(FetchDescriptor<MemoryItem>())) ?? []).map { ExportParser.normalizedKey($0.content) })
        var added = 0
        for fact in facts where existing.insert(ExportParser.normalizedKey(fact)).inserted {
            context.insert(MemoryItem(content: fact))
            added += 1
        }
        return added
    }

    @MainActor
    private static func saveSkills(_ projects: [ImportedProject], into context: ModelContext) -> Int {
        var existing = Set(((try? context.fetch(FetchDescriptor<Skill>())) ?? []).map { $0.name.lowercased() })
        var added = 0
        for project in projects {
            let slug = skillSlug(from: project.name)
            guard !slug.isEmpty, existing.insert(slug.lowercased()).inserted else { continue }
            context.insert(Skill(name: slug, summary: skillSummary(for: project), instructions: skillBody(for: project)))
            added += 1
        }
        return added
    }

    static func skillSummary(for project: ImportedProject) -> String {
        let description = project.description.replacingOccurrences(of: "\n", with: " ")
        if !description.isEmpty {
            return description.count <= 160 ? description : String(description.prefix(160)) + "…"
        }
        return "Context and instructions from the Claude project “\(project.name)”"
    }

    static func skillBody(for project: ImportedProject) -> String {
        var body = project.instructions.isEmpty ? project.description : project.instructions
        if !project.docs.isEmpty {
            body += "\n\n## Project files\n"
            for doc in project.docs {
                body += "\n### \(doc.name)\n\(doc.content)\n"
            }
        }
        if body.count > 20_000 {
            body = String(body.prefix(20_000)) + "\n…"
        }
        return body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func skillSlug(from name: String) -> String {
        let mapped = name.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        }
        var slug = String(mapped)
        while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.count > 48 { slug = String(slug.prefix(48)).trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
        return slug
    }

    // MARK: - Learn about me

    @MainActor
    static func extractMemories(
        from context: ModelContext,
        client: OllamaClient,
        model: String,
        maxConversations: Int = 40,
        progress: (Double) -> Void
    ) async -> [String] {
        let claudeTag = ExportKind.claude.modelTag
        let chatGPTTag = ExportKind.chatgpt.modelTag
        var descriptor = FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.model == claudeTag || $0.model == chatGPTTag },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = maxConversations

        let conversations = (try? context.fetch(descriptor)) ?? []
        var userTexts: [String] = []
        for conversation in conversations {
            for message in conversation.sortedMessages where message.role == .user {
                let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { userTexts.append(text) }
            }
        }
        guard !userTexts.isEmpty else {
            progress(1.0)
            return []
        }

        let batches = batchStrings(userTexts, maxChars: 6000)
        var candidates: [String] = []
        let batchCount = Double(max(batches.count, 1))

        for (i, batch) in batches.enumerated() {
            progress(Double(i) / batchCount * 0.95)

            let prompt = """
            Review these excerpts from the user's past chat messages. Return ONLY a JSON array of short third-person durable facts about the user (preferences, work, projects, people, places, tools they use). Each fact one string, 8–200 characters. No markdown, no commentary. Do not include secrets, passwords, financial account numbers, or one-off trivia. Example: ["Works as a software engineer","Prefers dark mode UIs"]

            Messages:
            \(batch)
            """

            let messages = [OllamaChatMessage(role: "user", content: prompt)]
            guard let raw = try? await client.complete(model: model, messages: messages, temperature: 0.2) else {
                continue
            }
            candidates.append(contentsOf: parseJSONStringArray(from: raw))
            await Task.yield()
        }

        progress(1.0)
        return ExportParser.dedupe(candidates)
    }

    static func batchStrings(_ strings: [String], maxChars: Int) -> [String] {
        var batches: [String] = []
        var current = ""
        for s in strings {
            let piece = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            let addition = current.isEmpty ? piece : current + "\n---\n" + piece
            if addition.count > maxChars, !current.isEmpty {
                batches.append(current)
                current = piece.count > maxChars ? String(piece.prefix(maxChars)) : piece
            } else if addition.count > maxChars {
                batches.append(String(piece.prefix(maxChars)))
                current = ""
            } else {
                current = addition
            }
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    static func parseJSONStringArray(from text: String) -> [String] {
        guard let start = text.firstIndex(of: "["),
              let end = text.lastIndex(of: "]"),
              start < end,
              let data = String(text[start ... end]).data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        return array.compactMap { item in
            guard let s = item as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
    }

    // MARK: - Imported ID list

    private static func loadImportedIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: importedIDsKey) ?? [])
    }

    private static func persistImportedIDs(_ ids: Set<String>) {
        UserDefaults.standard.set(Array(ids), forKey: importedIDsKey)
    }
}

// MARK: - Dedupe and update

/// What's already in the store, so a re-import updates changed chats, skips unchanged ones, and doesn't bring back
/// chats the user deleted.
@MainActor
struct ImportIndex {
    private var bySourceID: [String: Conversation] = [:]
    /// Chats imported by the older importer, which didn't store a source ID. Matched by title and start time.
    private var legacyByKey: [String: Conversation] = [:]
    private var seenThisRun: Set<String> = []
    private(set) var importedIDs: Set<String>

    init(context: ModelContext, previouslyImported: Set<String>) {
        importedIDs = previouslyImported
        let claudeTag = ExportKind.claude.modelTag
        let chatGPTTag = ExportKind.chatgpt.modelTag
        let descriptor = FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.sourceID != nil || $0.model == claudeTag || $0.model == chatGPTTag }
        )
        for conversation in (try? context.fetch(descriptor)) ?? [] {
            if let id = conversation.sourceID {
                bySourceID[id] = conversation
            } else {
                legacyByKey[Self.legacyKey(title: conversation.title, createdAt: conversation.createdAt)] = conversation
            }
        }
    }

    static func legacyKey(title: String, createdAt: Date) -> String {
        "\(Int(createdAt.timeIntervalSince1970))|\(title.lowercased())"
    }

    mutating func apply(_ imported: ImportedConversation, into context: ModelContext, summary: inout ImportSummary) {
        // The same chat twice in one import (for example the zip and the unzipped file both picked).
        guard seenThisRun.insert(imported.sourceID).inserted else {
            summary.conversationsSkipped += 1
            return
        }

        var existing = bySourceID[imported.sourceID]
        if existing == nil,
           let legacy = legacyByKey.removeValue(forKey: Self.legacyKey(title: imported.title, createdAt: imported.createdAt)) {
            legacy.sourceID = imported.sourceID
            legacy.sourceUpdatedAt = legacy.updatedAt
            bySourceID[imported.sourceID] = legacy
            existing = legacy
        }

        if let existing {
            importedIDs.insert(imported.sourceID)
            let known = existing.sourceUpdatedAt ?? existing.updatedAt
            guard imported.updatedAt.timeIntervalSince(known) > 1 else {
                summary.conversationsSkipped += 1
                return
            }
            for message in existing.messages {
                context.delete(message)
            }
            existing.messages = []
            existing.title = imported.title
            existing.updatedAt = max(existing.updatedAt, imported.updatedAt)
            existing.sourceUpdatedAt = imported.updatedAt
            append(imported.messages, to: existing)
            summary.conversationsUpdated += 1
            summary.messagesImported += imported.messages.count
            return
        }

        // Imported before but no longer in the store: the user deleted it, so leave it gone.
        if importedIDs.contains(imported.sourceID) {
            summary.conversationsSkipped += 1
            return
        }

        let conversation = Conversation(title: imported.title, model: imported.kind.modelTag)
        conversation.createdAt = imported.createdAt
        conversation.updatedAt = imported.updatedAt
        conversation.sourceID = imported.sourceID
        conversation.sourceUpdatedAt = imported.updatedAt
        context.insert(conversation)
        append(imported.messages, to: conversation)

        bySourceID[imported.sourceID] = conversation
        importedIDs.insert(imported.sourceID)
        summary.conversationsImported += 1
        summary.messagesImported += imported.messages.count
    }

    private func append(_ messages: [ImportedMessage], to conversation: Conversation) {
        for imported in messages {
            let message = Message(role: imported.role == "user" ? .user : .assistant, content: imported.text)
            message.createdAt = imported.createdAt
            conversation.messages.append(message)
        }
    }
}
