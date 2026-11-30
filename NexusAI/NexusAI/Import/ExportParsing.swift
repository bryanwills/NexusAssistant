import Foundation

// Pure, Foundation-only parsing for Claude and ChatGPT data exports.
// Nothing here touches SwiftData or Apple-only frameworks, so it can be unit tested anywhere.

// MARK: - Parsed types

nonisolated enum ExportKind: String, Sendable, Equatable, CaseIterable {
    case claude
    case chatgpt

    /// Value stored in `Conversation.model` for chats that came from an export.
    var modelTag: String {
        switch self {
        case .claude: "claude (imported)"
        case .chatgpt: "chatgpt (imported)"
        }
    }

    var displayName: String {
        switch self {
        case .claude: "Claude"
        case .chatgpt: "ChatGPT"
        }
    }
}

nonisolated struct ImportedMessage: Sendable, Equatable {
    let role: String
    let text: String
    let createdAt: Date
}

nonisolated struct ImportedConversation: Sendable, Equatable {
    /// Stable ID from the export. ChatGPT IDs are prefixed with "chatgpt:" so they never collide with Claude UUIDs.
    let sourceID: String
    let kind: ExportKind
    let title: String
    let createdAt: Date
    let updatedAt: Date
    let messages: [ImportedMessage]
}

nonisolated struct ImportedProjectDoc: Sendable, Equatable {
    let name: String
    let content: String
}

nonisolated struct ImportedProject: Sendable, Equatable {
    let name: String
    let description: String
    let instructions: String
    let docs: [ImportedProjectDoc]
}

// MARK: - Errors

nonisolated enum ExportImportError: LocalizedError, Equatable {
    case nothingFound(filesSeen: [String])
    case unrecognizedConversations(file: String, fieldsFound: [String])
    case invalidJSON(file: String, detail: String)
    case notAList(file: String)
    case unreadableArchive(file: String, detail: String)

    var errorDescription: String? {
        switch self {
        case let .nothingFound(files):
            let shown = files.prefix(10).joined(separator: ", ")
            let more = files.count > 10 ? ", and \(files.count - 10) more" : ""
            let seen = files.isEmpty ? "no readable files" : shown + more
            return "Nexus didn't find any chats, memories or projects in what you picked. "
                + "It looks for conversations.json, memories.json and project files, and it saw: \(seen). "
                + "Claude can send the export as several zip files, so select all of them, or at least the one with conversations.json."
        case let .unrecognizedConversations(file, fields):
            let list = fields.isEmpty ? "no fields" : fields.prefix(8).joined(separator: ", ")
            return "\(file) isn't a format Nexus knows. It expects a Claude export (each chat has \"chat_messages\") "
                + "or a ChatGPT export (each chat has \"mapping\"). The first chat has these fields instead: \(list)."
        case let .invalidJSON(file, detail):
            return "\(file) isn't valid JSON (\(detail)). The download may be cut off, so try downloading the export again."
        case let .notAList(file):
            return "\(file) should be a list of chats, but it starts with something else. Nexus expects a Claude or ChatGPT conversations.json."
        case let .unreadableArchive(file, detail):
            return "Couldn't open \(file): \(detail)"
        }
    }
}

// MARK: - File roles

/// What a file inside an export is for.
nonisolated enum ExportFileRole: String, Sendable, Equatable {
    case conversations
    case memories
    case projects
    case archive
    /// Known file that Nexus deliberately never reads (login history, account details, artifacts…).
    case ignored
    /// JSON with an unfamiliar name. Small ones get sniffed.
    case unknown

    /// Largest unknown JSON file Nexus will open to see what it is.
    static let sniffLimitBytes = 25 * 1024 * 1024

    private static let ignoredNames: Set<String> = [
        "users.json", "user.json", "login_history.json", "routines.json", "routine_runs.json",
        "comments.json", "artifact.json", "message_feedback.json", "shared_conversations.json",
        "model_comparisons.json", "user_settings.json", "chat.html",
    ]

    private static let ignoredFolders: Set<String> = [
        "__macosx", "frames", "artifacts", "claude_code_cloud", "light_metadata",
    ]

    static func classify(path: String) -> ExportFileRole {
        let normalized = path.replacingOccurrences(of: "\\", with: "/").lowercased()
        let components = normalized.split(separator: "/").map(String.init)
        guard let name = components.last, !name.isEmpty else { return .ignored }

        if name.hasPrefix(".") || components.contains(where: { ignoredFolders.contains($0) }) {
            return .ignored
        }
        if name.hasSuffix(".zip") { return .archive }
        guard name.hasSuffix(".json") else { return .ignored }
        if ignoredNames.contains(name) { return .ignored }

        if name == "conversations.json" || isSplitConversationsName(name) { return .conversations }
        if name.contains("memor") { return .memories }
        if name == "projects.json" || components.dropLast().contains("projects") { return .projects }
        return .unknown
    }

    /// ChatGPT splits big exports into conversations-000.json, conversations-001.json…
    private static func isSplitConversationsName(_ name: String) -> Bool {
        guard name.hasPrefix("conversations"), name.hasSuffix(".json") else { return false }
        let middle = name.dropFirst("conversations".count).dropLast(".json".count)
        guard let first = middle.first, first == "-" || first == "_" else { return false }
        let digits = middle.dropFirst()
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }

    /// Looks inside a small JSON file with an unfamiliar name.
    static func sniff(_ data: Data) -> ExportFileRole {
        guard let first = JSONArrayScanner.firstSignificantByte(in: data) else { return .ignored }
        if first == UInt8(ascii: "[") {
            guard var scanner = try? JSONArrayScanner(data: data),
                  let range = try? scanner.nextElement(),
                  let element = try? JSONSerialization.jsonObject(with: data.subdata(in: range), options: [.fragmentsAllowed]),
                  let dict = element as? [String: Any] else { return .ignored }
            if ExportParser.kind(of: dict) != nil { return .conversations }
            if ExportParser.looksLikeProject(dict) { return .projects }
            return .ignored
        }
        guard first == UInt8(ascii: "{"),
              let dict = (try? JSONSerialization.jsonObject(with: JSONArrayScanner.strippingBOM(data))) as? [String: Any]
        else { return .ignored }
        if ExportParser.kind(of: dict) != nil || ExportParser.wrappedConversations(in: dict) != nil { return .conversations }
        if dict.keys.contains(where: { $0.lowercased().contains("memor") }) { return .memories }
        if ExportParser.looksLikeProject(dict) || dict["projects"] is [Any] { return .projects }
        return .ignored
    }
}

// MARK: - Streaming JSON array scanner

/// Walks the top level of a JSON array and returns the byte range of each element without parsing the whole file.
/// This keeps memory flat for a conversations.json of several hundred MB: only one chat is parsed at a time.
nonisolated struct JSONArrayScanner {
    nonisolated enum ScanError: Error, Equatable {
        case notAnArray
        case truncated(fraction: Double)
        case unexpected(byte: UInt8, offset: Int)
    }

    let data: Data
    private(set) var offset: Int
    private(set) var isFinished = false
    private var elementsRead = 0

    var byteCount: Int { data.count }

    init(data: Data) throws {
        self.data = data
        var position = Self.bomLength(data)
        let opened: Bool = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            while position < bytes.count, Self.isWhitespace(bytes[position]) { position += 1 }
            guard position < bytes.count, bytes[position] == UInt8(ascii: "[") else { return false }
            position += 1
            return true
        }
        guard opened else { throw ScanError.notAnArray }
        self.offset = position
    }

    static func firstSignificantByte(in data: Data) -> UInt8? {
        data.withUnsafeBytes { raw -> UInt8? in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = bomLength(data)
            while i < bytes.count, isWhitespace(bytes[i]) { i += 1 }
            return i < bytes.count ? bytes[i] : nil
        }
    }

    static func strippingBOM(_ data: Data) -> Data {
        let n = bomLength(data)
        return n == 0 ? data : data.subdata(in: data.startIndex + n ..< data.endIndex)
    }

    /// Range of the next element (indices into `data`), or nil after the closing bracket.
    mutating func nextElement() throws -> Range<Data.Index>? {
        guard !isFinished else { return nil }
        let source = data
        let total = source.count
        let needsComma = elementsRead > 0
        var newOffset = offset

        let result: (start: Int, end: Int)? = try source.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = newOffset
            func skipWhitespace() { while i < total, Self.isWhitespace(bytes[i]) { i += 1 } }

            skipWhitespace()
            guard i < total else { throw ScanError.truncated(fraction: 1) }
            if bytes[i] == UInt8(ascii: "]") {
                newOffset = i + 1
                return nil
            }
            if needsComma {
                guard bytes[i] == UInt8(ascii: ",") else { throw ScanError.unexpected(byte: bytes[i], offset: i) }
                i += 1
                skipWhitespace()
                guard i < total else { throw ScanError.truncated(fraction: 1) }
            }

            let start = i
            var depth = 0
            var inString = false
            var escaped = false

            scan: while i < total {
                let c = bytes[i]
                if inString {
                    if escaped {
                        escaped = false
                    } else if c == UInt8(ascii: "\\") {
                        escaped = true
                    } else if c == UInt8(ascii: "\"") {
                        inString = false
                        if depth == 0 { i += 1; break scan }
                    }
                    i += 1
                    continue
                }
                switch c {
                case UInt8(ascii: "\""):
                    inString = true
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    if depth == 0 { break scan }
                    depth -= 1
                    if depth == 0 { i += 1; break scan }
                case UInt8(ascii: ","):
                    if depth == 0 { break scan }
                default:
                    break
                }
                i += 1
            }

            if depth != 0 || inString {
                throw ScanError.truncated(fraction: Double(start) / Double(max(total, 1)))
            }
            var end = i
            while end > start, Self.isWhitespace(bytes[end - 1]) { end -= 1 }
            guard end > start else { throw ScanError.unexpected(byte: i < total ? bytes[i] : 0, offset: i) }
            newOffset = i
            return (start, end)
        }

        offset = newOffset
        guard let result else {
            isFinished = true
            return nil
        }
        elementsRead += 1
        return data.startIndex + result.start ..< data.startIndex + result.end
    }

    private static func bomLength(_ data: Data) -> Int {
        data.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
    }

    private static func isWhitespace(_ c: UInt8) -> Bool {
        c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09
    }
}

// MARK: - Conversation reader

/// Reads one conversations file a batch at a time. Use from one task at a time.
nonisolated final class ConversationReader: @unchecked Sendable {
    let fileLabel: String
    private let data: Data
    private var scanner: JSONArrayScanner?
    private var preloaded: [Any] = []
    private var preloadedIndex = 0
    private var elementNumber = 0
    private var sawConversation = false

    /// Entries that were not chats at all.
    private(set) var unrecognizedCount = 0
    /// Chats that had no readable messages.
    private(set) var emptyCount = 0
    private(set) var kindsSeen: Set<ExportKind> = []

    convenience init(url: URL, fileLabel: String) throws {
        try self.init(data: Data(contentsOf: url, options: [.mappedIfSafe]), fileLabel: fileLabel)
    }

    init(data: Data, fileLabel: String) throws {
        self.fileLabel = fileLabel
        self.data = data

        guard let first = JSONArrayScanner.firstSignificantByte(in: data) else {
            throw ExportImportError.invalidJSON(file: fileLabel, detail: "the file is empty")
        }
        switch first {
        case UInt8(ascii: "["):
            scanner = try JSONArrayScanner(data: data)
        case UInt8(ascii: "{"):
            let object: Any
            do {
                object = try JSONSerialization.jsonObject(with: JSONArrayScanner.strippingBOM(data))
            } catch {
                throw ExportImportError.invalidJSON(file: fileLabel, detail: "it couldn't be read as JSON")
            }
            guard let dict = object as? [String: Any] else { throw ExportImportError.notAList(file: fileLabel) }
            if let wrapped = ExportParser.wrappedConversations(in: dict) {
                preloaded = wrapped
            } else if ExportParser.kind(of: dict) != nil {
                preloaded = [dict]
            } else {
                throw ExportImportError.unrecognizedConversations(file: fileLabel, fieldsFound: dict.keys.sorted())
            }
        default:
            throw ExportImportError.notAList(file: fileLabel)
        }
    }

    /// How far through the file reading has got, 0…1.
    var fractionRead: Double {
        if let scanner {
            return scanner.isFinished ? 1 : Double(scanner.offset) / Double(max(scanner.byteCount, 1))
        }
        return preloaded.isEmpty ? 1 : Double(preloadedIndex) / Double(preloaded.count)
    }

    /// Up to `maxCount` parsed chats. An empty result means the file is done.
    func nextBatch(maxCount: Int = 25) throws -> [ImportedConversation] {
        var batch: [ImportedConversation] = []
        while batch.count < maxCount {
            guard let element = try nextElement() else { break }
            guard let dict = element as? [String: Any] else {
                unrecognizedCount += 1
                continue
            }
            guard let kind = ExportParser.kind(of: dict) else {
                if !sawConversation {
                    throw ExportImportError.unrecognizedConversations(file: fileLabel, fieldsFound: dict.keys.sorted())
                }
                unrecognizedCount += 1
                continue
            }
            sawConversation = true
            kindsSeen.insert(kind)
            if let conversation = ExportParser.conversation(from: dict) {
                batch.append(conversation)
            } else {
                emptyCount += 1
            }
        }
        return batch
    }

    /// Reads every remaining chat. Handy for tests and small files.
    func readAll() throws -> [ImportedConversation] {
        var all: [ImportedConversation] = []
        while true {
            let batch = try nextBatch(maxCount: 100)
            if batch.isEmpty { return all }
            all.append(contentsOf: batch)
        }
    }

    private func nextElement() throws -> Any? {
        if var current = scanner {
            defer { scanner = current }
            let range: Range<Data.Index>?
            do {
                range = try current.nextElement()
            } catch let error as JSONArrayScanner.ScanError {
                throw describe(error)
            }
            guard let range else { return nil }
            elementNumber += 1
            do {
                return try JSONSerialization.jsonObject(with: data.subdata(in: range), options: [.fragmentsAllowed])
            } catch {
                throw ExportImportError.invalidJSON(file: fileLabel, detail: "chat number \(elementNumber) is damaged")
            }
        }
        guard preloadedIndex < preloaded.count else { return nil }
        defer { preloadedIndex += 1 }
        elementNumber += 1
        return preloaded[preloadedIndex]
    }

    private func describe(_ error: JSONArrayScanner.ScanError) -> ExportImportError {
        switch error {
        case .notAnArray:
            return .notAList(file: fileLabel)
        case let .truncated(fraction):
            let percent = Int((fraction * 100).rounded())
            return .invalidJSON(file: fileLabel, detail: "it ends in the middle of a chat, about \(percent)% of the way through")
        case let .unexpected(_, offset):
            return .invalidJSON(file: fileLabel, detail: "unexpected character after chat number \(elementNumber) at byte \(offset)")
        }
    }
}

// MARK: - Parser

nonisolated enum ExportParser {
    /// Placeholder Claude writes into the flat `text` field wherever a tool call, artifact or thinking block was.
    static let unsupportedBlockPlaceholder = "This block is not supported on your current device yet."

    // MARK: Format detection

    static func kind(of dict: [String: Any]) -> ExportKind? {
        if dict["chat_messages"] != nil { return .claude }
        if dict["mapping"] is [String: Any] { return .chatgpt }
        return nil
    }

    /// `{"conversations": [...]}` style wrappers.
    static func wrappedConversations(in dict: [String: Any]) -> [Any]? {
        for key in ["conversations", "chats", "items", "data"] {
            if let array = dict[key] as? [Any],
               let first = array.first(where: { $0 is [String: Any] }) as? [String: Any],
               kind(of: first) != nil {
                return array
            }
        }
        return nil
    }

    static func conversation(from dict: [String: Any]) -> ImportedConversation? {
        switch kind(of: dict) {
        case .claude: claudeConversation(dict)
        case .chatgpt: chatGPTConversation(dict)
        case nil: nil
        }
    }

    // MARK: Claude

    static func claudeConversation(_ dict: [String: Any]) -> ImportedConversation? {
        guard let id = string(dict["uuid"]) ?? string(dict["id"]), !id.isEmpty else { return nil }
        let createdAt = date(dict["created_at"]) ?? Date(timeIntervalSince1970: 0)
        let updatedAt = date(dict["updated_at"]) ?? createdAt

        let raw = (dict["chat_messages"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        let messages = claudeMainBranch(raw).compactMap { claudeMessage($0, fallbackDate: createdAt) }
        guard !messages.isEmpty else { return nil }

        var title = (string(dict["name"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { title = fallbackTitle(from: messages) }

        return ImportedConversation(
            sourceID: id,
            kind: .claude,
            title: title,
            createdAt: createdAt,
            updatedAt: max(updatedAt, createdAt),
            messages: messages
        )
    }

    /// Claude keeps every edited or retried branch in `chat_messages`. When a chat branched, follow
    /// `parent_message_uuid` back from the newest leaf so Nexus gets the conversation as it was last seen.
    static func claudeMainBranch(_ raw: [[String: Any]]) -> [[String: Any]] {
        guard raw.count > 1 else { return raw }
        var byID: [String: [String: Any]] = [:]
        var childCount: [String: Int] = [:]
        for message in raw {
            guard let id = string(message["uuid"]), let parent = string(message["parent_message_uuid"]) else {
                return raw
            }
            byID[id] = message
            childCount[parent, default: 0] += 1
        }
        guard childCount.values.contains(where: { $0 > 1 }) else { return raw }

        let leaves = raw.filter { childCount[string($0["uuid"]) ?? ""] == nil }
        guard let leaf = leaves.max(by: { (date($0["created_at"]) ?? .distantPast) < (date($1["created_at"]) ?? .distantPast) })
        else { return raw }

        var chain: [[String: Any]] = []
        var visited: Set<String> = []
        var current: [String: Any]? = leaf
        while let message = current, let id = string(message["uuid"]), visited.insert(id).inserted {
            chain.append(message)
            current = string(message["parent_message_uuid"]).flatMap { byID[$0] }
        }
        return chain.reversed()
    }

    static func claudeMessage(_ raw: [String: Any], fallbackDate: Date) -> ImportedMessage? {
        let role: String
        switch (string(raw["sender"]) ?? "").lowercased() {
        case "human", "user": role = "user"
        case "assistant": role = "assistant"
        default: return nil
        }

        var text = claudeContentText(raw["content"])
        if text.isEmpty {
            text = cleanText(string(raw["text"]) ?? "")
        }

        var attachmentNames: Set<String> = []
        for item in raw["attachments"] as? [Any] ?? [] {
            guard let attachment = item as? [String: Any] else { continue }
            let name = string(attachment["file_name"]) ?? "attachment"
            attachmentNames.insert(name)
            let extracted = (string(attachment["extracted_content"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let block = extracted.isEmpty
                ? "[Attachment: \(name)]"
                : "[Attachment: \(name)]\n\(String(extracted.prefix(4000)))"
            text = text.isEmpty ? block : text + "\n\n" + block
        }
        for key in ["files", "files_v2"] {
            for item in raw[key] as? [Any] ?? [] {
                guard let file = item as? [String: Any], let name = string(file["file_name"]),
                      attachmentNames.insert(name).inserted else { continue }
                let block = "[File: \(name)]"
                text = text.isEmpty ? block : text + "\n\n" + block
            }
        }

        text = cleanText(text)
        guard !text.isEmpty else { return nil }
        return ImportedMessage(role: role, text: text, createdAt: date(raw["created_at"]) ?? fallbackDate)
    }

    /// Text blocks only. Tool calls, tool results, thinking and injected prompts are left out.
    static func claudeContentText(_ value: Any?) -> String {
        guard let blocks = value as? [Any] else { return "" }
        var parts: [String] = []
        for item in blocks {
            guard let block = item as? [String: Any],
                  (string(block["type"]) ?? "text").lowercased() == "text",
                  let text = string(block["text"]) else { continue }
            let cleaned = cleanText(text)
            if !cleaned.isEmpty { parts.append(cleaned) }
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: ChatGPT

    static func chatGPTConversation(_ dict: [String: Any]) -> ImportedConversation? {
        guard let mapping = dict["mapping"] as? [String: Any],
              let id = string(dict["conversation_id"]) ?? string(dict["id"]), !id.isEmpty else { return nil }
        let createdAt = date(dict["create_time"]) ?? Date(timeIntervalSince1970: 0)
        let updatedAt = date(dict["update_time"]) ?? createdAt

        var nodeID = string(dict["current_node"]) ?? latestLeaf(in: mapping)
        var path: [[String: Any]] = []
        var visited: Set<String> = []
        while let current = nodeID, visited.insert(current).inserted, let node = mapping[current] as? [String: Any] {
            path.append(node)
            nodeID = string(node["parent"])
        }

        let messages = path.reversed().compactMap { node -> ImportedMessage? in
            guard let message = node["message"] as? [String: Any] else { return nil }
            return chatGPTMessage(message, fallbackDate: createdAt)
        }
        guard !messages.isEmpty else { return nil }

        var title = (string(dict["title"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { title = fallbackTitle(from: messages) }

        return ImportedConversation(
            sourceID: "chatgpt:" + id,
            kind: .chatgpt,
            title: title,
            createdAt: createdAt,
            updatedAt: max(updatedAt, createdAt),
            messages: messages
        )
    }

    private static func latestLeaf(in mapping: [String: Any]) -> String? {
        var best: (id: String, time: Double)?
        for (id, value) in mapping {
            guard let node = value as? [String: Any] else { continue }
            let children = node["children"] as? [Any] ?? []
            guard children.isEmpty else { continue }
            let time = double((node["message"] as? [String: Any])?["create_time"]) ?? 0
            if best == nil || time > best!.time { best = (id, time) }
        }
        return best?.id
    }

    static func chatGPTMessage(_ message: [String: Any], fallbackDate: Date) -> ImportedMessage? {
        let role: String
        switch (string((message["author"] as? [String: Any])?["role"]) ?? "").lowercased() {
        case "user": role = "user"
        case "assistant": role = "assistant"
        default: return nil
        }
        if let recipient = string(message["recipient"]), recipient != "all" { return nil }
        if let metadata = message["metadata"] as? [String: Any],
           (metadata["is_visually_hidden_from_conversation"] as? Bool) == true { return nil }

        guard let content = message["content"] as? [String: Any] else { return nil }
        let contentType = (string(content["content_type"]) ?? "text").lowercased()
        let skippedTypes: Set<String> = ["thoughts", "reasoning_recap", "user_editable_context", "model_editable_context", "tether_browsing_display"]
        guard !skippedTypes.contains(contentType) else { return nil }

        var text = ""
        if let parts = content["parts"] as? [Any] {
            text = parts.compactMap { $0 as? String }.joined(separator: "\n")
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let single = string(content["text"]) {
            text = single
        }
        text = cleanText(text)
        guard !text.isEmpty else { return nil }
        return ImportedMessage(role: role, text: text, createdAt: date(message["create_time"]) ?? fallbackDate)
    }

    // MARK: Memories

    private static let memorySkipKeys: Set<String> = [
        "path", "uuid", "id", "account_uuid", "created_at", "updated_at", "type", "name", "filename", "file_name",
    ]

    /// Facts from a memories file: Claude's `conversations_memory`, `project_memories` and `memory_files`, or any
    /// similar JSON. Plain Markdown memory files work too.
    static func memories(from data: Data) -> [String] {
        let stripped = JSONArrayScanner.strippingBOM(data)
        guard let root = try? JSONSerialization.jsonObject(with: stripped, options: [.fragmentsAllowed]) else {
            guard let text = String(data: stripped, encoding: .utf8) else { return [] }
            return memoryFacts(from: [text])
        }
        var blobs: [String] = []
        // A bare list or string is all memory. In an object, only text under memory-ish keys counts.
        collectMemoryText(root, insideMemory: !(root is [String: Any]), into: &blobs)
        return memoryFacts(from: blobs)
    }

    private static func collectMemoryText(_ value: Any, insideMemory: Bool, into blobs: inout [String]) {
        if let text = value as? String {
            if insideMemory { blobs.append(text) }
        } else if let array = value as? [Any] {
            for item in array { collectMemoryText(item, insideMemory: insideMemory, into: &blobs) }
        } else if let dict = value as? [String: Any] {
            for key in dict.keys.sorted() {
                let lower = key.lowercased()
                guard !memorySkipKeys.contains(lower), !lower.hasSuffix("_at"), !lower.hasSuffix("_uuid"), let child = dict[key] else { continue }
                let isMemoryKey = lower.contains("memor") || ["content", "text", "fact", "facts", "value"].contains(lower)
                collectMemoryText(child, insideMemory: isMemoryKey || insideMemory, into: &blobs)
            }
        }
    }

    static func memoryFacts(from blobs: [String]) -> [String] {
        var facts: [String] = []
        for blob in blobs {
            for rawLine in stripFrontMatter(blob).components(separatedBy: .newlines) {
                var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("```") || line.hasPrefix("---") || line.hasPrefix("|") {
                    continue
                }
                line = stripListPrefix(line)
                if isBoldHeading(line) { continue }
                line = line
                    .replacingOccurrences(of: "**", with: "")
                    .replacingOccurrences(of: "__", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if line.hasSuffix(":"), line.count < 60 { continue }
                if looksLikeNoise(line) { continue }
                for piece in line.count > 300 ? splitSentences(line) : [line] where (8 ... 400).contains(piece.count) {
                    facts.append(piece)
                }
            }
        }
        return dedupe(facts)
    }

    /// A short line that is bold from end to end, like "**Work context**", is a section heading, not a fact.
    private static func isBoldHeading(_ line: String) -> Bool {
        guard line.count < 60, line.hasPrefix("**") || line.hasPrefix("__") else { return false }
        let marker = String(line.prefix(2))
        var inner = line
        if inner.hasSuffix(":") { inner.removeLast() }
        guard inner.hasSuffix(marker), inner.count > 4 else { return false }
        let body = inner.dropFirst(2).dropLast(2)
        return !body.contains(marker) && !(body.last.map { ".!?".contains($0) } ?? false)
    }

    private static func stripFrontMatter(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("---") else { return text }
        let afterOpen = trimmed.dropFirst(3)
        guard let close = afterOpen.range(of: "\n---") else { return text }
        return String(afterOpen[close.upperBound...])
    }

    private static func stripListPrefix(_ line: String) -> String {
        var t = line
        for prefix in ["- [ ] ", "- [x] ", "- ", "* ", "• ", "+ "] where t.hasPrefix(prefix) {
            t = String(t.dropFirst(prefix.count))
            break
        }
        if let dot = t.firstIndex(where: { $0 == "." || $0 == ")" }), (1 ... 3).contains(t.distance(from: t.startIndex, to: dot)),
           t[..<dot].allSatisfy(\.isNumber) {
            t = String(t[t.index(after: dot)...])
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func looksLikeNoise(_ line: String) -> Bool {
        if !line.contains(" ") {
            if line.hasPrefix("/") || line.contains("://") { return true }
            if UUID(uuidString: line) != nil { return true }
            if date(line) != nil { return true }
        }
        return false
    }

    private static func splitSentences(_ text: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        let characters = Array(text)
        for (i, ch) in characters.enumerated() {
            current.append(ch)
            let isEnd = ch == "." || ch == "!" || ch == "?"
            let nextIsSpace = i + 1 < characters.count && characters[i + 1] == " "
            let afterIsUpper = i + 2 < characters.count && characters[i + 2].isUppercase
            if isEnd, nextIsSpace, afterIsUpper {
                sentences.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
        }
        let rest = current.trimmingCharacters(in: .whitespaces)
        if !rest.isEmpty { sentences.append(rest) }
        return sentences
    }

    // MARK: Projects

    static func looksLikeProject(_ dict: [String: Any]) -> Bool {
        guard string(dict["name"]) != nil else { return false }
        return dict["prompt_template"] != nil || dict["docs"] != nil || dict["custom_instructions"] != nil
    }

    /// Accepts projects.json (a list), one project per file, or `{"projects": [...]}`.
    static func projects(from data: Data) -> [ImportedProject] {
        guard let root = try? JSONSerialization.jsonObject(with: JSONArrayScanner.strippingBOM(data)) else { return [] }
        let candidates: [Any]
        if let array = root as? [Any] {
            candidates = array
        } else if let dict = root as? [String: Any] {
            candidates = dict["projects"] as? [Any] ?? [dict]
        } else {
            return []
        }
        return candidates.compactMap { ($0 as? [String: Any]).flatMap(project(from:)) }
    }

    static func project(from dict: [String: Any]) -> ImportedProject? {
        let name = (string(dict["name"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let description = (string(dict["description"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let instructions = (string(dict["prompt_template"]) ?? string(dict["custom_instructions"]) ?? string(dict["instructions"]) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var docs: [ImportedProjectDoc] = []
        for key in ["docs", "files", "knowledge"] {
            for item in dict[key] as? [Any] ?? [] {
                guard let doc = item as? [String: Any] else { continue }
                let content = (string(doc["content"]) ?? string(doc["text"]) ?? string(doc["extracted_content"]) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !content.isEmpty else { continue }
                let docName = string(doc["filename"]) ?? string(doc["file_name"]) ?? string(doc["name"]) ?? string(doc["title"]) ?? "doc"
                docs.append(ImportedProjectDoc(name: docName, content: content))
            }
        }

        guard !instructions.isEmpty || !description.isEmpty || !docs.isEmpty else { return nil }
        return ImportedProject(name: name, description: description, instructions: instructions, docs: docs)
    }

    // MARK: Text helpers

    static func cleanText(_ text: String) -> String {
        var t = text.replacingOccurrences(of: unsupportedBlockPlaceholder, with: "")
        while t.contains("\n\n\n") {
            t = t.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func fallbackTitle(from messages: [ImportedMessage]) -> String {
        guard let first = messages.first(where: { $0.role == "user" }) ?? messages.first else { return "Imported chat" }
        let line = first.text.components(separatedBy: .newlines).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Imported chat" }
        return trimmed.count <= 60 ? trimmed : String(trimmed.prefix(60)) + "…"
    }

    static func dedupe(_ facts: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for fact in facts {
            let key = normalizedKey(fact)
            if seen.insert(key).inserted { result.append(fact) }
        }
        return result
    }

    /// Lowercased, whitespace collapsed, trailing punctuation dropped. Used to compare facts.
    static func normalizedKey(_ text: String) -> String {
        let collapsed = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.trimmingCharacters(in: CharacterSet(charactersIn: ".!;, "))
    }

    // MARK: JSON value helpers

    static func string(_ value: Any?) -> String? {
        value as? String
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue
        case let d as Double: d
        case let i as Int: Double(i)
        case let s as String: Double(s)
        default: nil
        }
    }

    // MARK: Dates

    nonisolated(unsafe) private static let isoWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let dateLock = NSLock()

    /// ISO 8601 strings (any number of fractional digits, Z or offset) or Unix seconds/milliseconds.
    static func date(_ value: Any?) -> Date? {
        if let s = value as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let seconds = Double(trimmed) { return epochDate(seconds) }
            dateLock.lock()
            defer { dateLock.unlock() }
            let normalized = normalizeFraction(trimmed)
            return isoWithFraction.date(from: normalized) ?? isoPlain.date(from: normalized) ?? isoPlain.date(from: trimmed)
        }
        if value is Bool { return nil }
        if let seconds = double(value) { return epochDate(seconds) }
        return nil
    }

    private static func epochDate(_ seconds: Double) -> Date? {
        guard seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds > 100_000_000_000 ? seconds / 1000 : seconds)
    }

    /// "…:10.123456Z" → "…:10.123Z" and "…:10Z" stays as is, since the fractional formatter wants exactly 3 digits.
    private static func normalizeFraction(_ s: String) -> String {
        guard let dot = s.firstIndex(of: "."), let tIndex = s.firstIndex(of: "T"), dot > tIndex else { return s }
        var end = s.index(after: dot)
        while end < s.endIndex, s[end].isNumber { end = s.index(after: end) }
        let digits = s[s.index(after: dot) ..< end]
        guard !digits.isEmpty else { return s }
        let fixed = String((digits + "000").prefix(3))
        return String(s[..<dot]) + "." + fixed + String(s[end...])
    }
}
