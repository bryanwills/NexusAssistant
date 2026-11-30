import Foundation
import Testing
#if canImport(NexusAI)
@testable import NexusAI
#else
@testable import ImportCore
#endif

// Tests for the export parser, zip reader and file locator. They use only Foundation, so
// scripts/test-import-parsing.sh can also run them on Linux.

// MARK: - Sample export

enum SampleExport {
    /// Two Claude chats in the 2026 format: content blocks, the "not supported" placeholder in `text`,
    /// a tool call, thinking, an attachment, and an edited message that created a branch.
    static let claudeConversations = #"""
    [
      {
        "uuid": "c-1",
        "name": "Nexus voice bug",
        "summary": "",
        "created_at": "2026-11-20T15:22:10.123456Z",
        "updated_at": "2026-11-20T16:00:00.654321+00:00",
        "account": {"uuid": "acct"},
        "chat_messages": [
          {
            "uuid": "m1", "parent_message_uuid": "00000000-0000-4000-8000-000000000000",
            "sender": "human", "created_at": "2026-11-20T15:22:10.123456Z",
            "text": "Why does Nexus stop hearing me?",
            "content": [{"type": "text", "text": "Why does Nexus stop hearing me?"}],
            "attachments": [{"file_name": "log.txt", "extracted_content": "mic session ended"}],
            "files": []
          },
          {
            "uuid": "m2", "parent_message_uuid": "m1",
            "sender": "assistant", "created_at": "2026-11-20T15:22:30Z",
            "text": "This block is not supported on your current device yet.\n\nThe mic isn't re-armed after speech.\n\nThis block is not supported on your current device yet.",
            "content": [
              {"type": "thinking", "thinking": "secret reasoning"},
              {"type": "tool_use", "name": "search", "input": {"q": "x"}},
              {"type": "tool_result", "content": [{"type": "text", "text": "tool output"}]},
              {"type": "text", "text": "The mic isn't re-armed after speech."}
            ]
          }
        ]
      },
      {
        "uuid": "c-2",
        "name": "",
        "created_at": "2026-11-21T10:00:00Z",
        "updated_at": "2026-11-21T10:05:00Z",
        "chat_messages": [
          {"uuid": "a", "parent_message_uuid": "00000000-0000-4000-8000-000000000000", "sender": "human",
           "created_at": "2026-11-21T10:00:00Z", "text": "Plan my homelab NAS", "content": []},
          {"uuid": "b", "parent_message_uuid": "a", "sender": "assistant",
           "created_at": "2026-11-21T10:00:05Z", "text": "Old answer", "content": [{"type": "text", "text": "Old answer"}]},
          {"uuid": "c", "parent_message_uuid": "a", "sender": "assistant",
           "created_at": "2026-11-21T10:01:00Z", "text": "Retried answer", "content": [{"type": "text", "text": "Retried answer"}]},
          {"uuid": "d", "parent_message_uuid": "c", "sender": "human",
           "created_at": "2026-11-21T10:02:00Z", "text": "Thanks", "content": [{"type": "text", "text": "Thanks"}]}
        ]
      }
    ]
    """#

    static let chatGPTConversations = #"""
    [
      {
        "title": "Grocery list",
        "create_time": 1764000000.5,
        "update_time": 1764000100,
        "conversation_id": "g-1",
        "current_node": "n3",
        "mapping": {
          "root": {"id": "root", "message": null, "parent": null, "children": ["n0"]},
          "n0": {"id": "n0", "parent": "root", "children": ["n1"], "message": {
            "author": {"role": "system"}, "content": {"content_type": "text", "parts": [""]},
            "metadata": {"is_visually_hidden_from_conversation": true}}},
          "n1": {"id": "n1", "parent": "n0", "children": ["n2", "n2b"], "message": {
            "author": {"role": "user"}, "create_time": 1764000001,
            "content": {"content_type": "text", "parts": ["Make me a grocery list"]}}},
          "n2b": {"id": "n2b", "parent": "n1", "children": [], "message": {
            "author": {"role": "assistant"}, "create_time": 1764000002,
            "content": {"content_type": "text", "parts": ["Abandoned branch"]}}},
          "n2": {"id": "n2", "parent": "n1", "children": ["n3"], "message": {
            "author": {"role": "assistant"}, "create_time": 1764000003,
            "content": {"content_type": "thoughts", "thoughts": []}}},
          "n3": {"id": "n3", "parent": "n2", "children": [], "message": {
            "author": {"role": "assistant"}, "create_time": 1764000004,
            "content": {"content_type": "text", "parts": ["Eggs, milk, Dove soap"]}}}
        }
      }
    ]
    """#

    static let memories = #"""
    {
      "account_uuid": "acct-123",
      "conversations_memory": "**Work context**\n\nBryan is a network engineer at a logistics company.\n\n**Personal**\n- Lives in Kentucky\n- Drinks Dunkin' butter pecan coffee",
      "project_memories": {"proj-1": "Building an iOS assistant called Nexus."},
      "memory_files": [
        {"path": "/memories/tools.md", "content": "---\ntitle: tools\n---\n# Tools\n- Uses a Flipper Zero\n", "updated_at": "2026-11-01T00:00:00Z"}
      ]
    }
    """#

    static let projects = #"""
    [
      {"uuid": "p1", "name": "Nexus App", "description": "iOS assistant", "prompt_template": "Use SwiftUI.",
       "docs": [{"filename": "spec.md", "content": "Voice first."}, {"filename": "empty.md", "content": ""}]},
      {"uuid": "p2", "name": "Empty project", "prompt_template": "", "docs": []}
    ]
    """#

    static func data(_ text: String) -> Data { Data(text.utf8) }
}

// MARK: - Conversations

@Suite struct ConversationParsingTests {
    @Test func parsesClaudeExportAndDropsPlaceholderText() throws {
        let reader = try ConversationReader(data: SampleExport.data(SampleExport.claudeConversations), fileLabel: "conversations.json")
        let chats = try reader.readAll()
        #expect(chats.count == 2)
        #expect(reader.kindsSeen == [.claude])

        let first = try #require(chats.first)
        #expect(first.sourceID == "c-1")
        #expect(first.kind == .claude)
        #expect(first.title == "Nexus voice bug")
        #expect(first.messages.count == 2)
        #expect(first.messages[0].role == "user")
        #expect(first.messages[0].text.contains("[Attachment: log.txt]"))
        #expect(first.messages[0].text.contains("mic session ended"))

        let answer = first.messages[1].text
        #expect(answer == "The mic isn't re-armed after speech.")
        #expect(!answer.contains("not supported"))
        #expect(!answer.contains("secret reasoning"))
        #expect(!answer.contains("tool output"))
        #expect(first.updatedAt > first.createdAt)
    }

    @Test func followsTheLatestBranchOfAnEditedChat() throws {
        let chats = try ConversationReader(data: SampleExport.data(SampleExport.claudeConversations), fileLabel: "c.json").readAll()
        let branched = try #require(chats.last)
        #expect(branched.messages.map(\.text) == ["Plan my homelab NAS", "Retried answer", "Thanks"])
        #expect(branched.title == "Plan my homelab NAS")
    }

    @Test func parsesChatGPTMappingTree() throws {
        let reader = try ConversationReader(data: SampleExport.data(SampleExport.chatGPTConversations), fileLabel: "conversations.json")
        let chats = try reader.readAll()
        #expect(reader.kindsSeen == [.chatgpt])
        let chat = try #require(chats.first)
        #expect(chat.sourceID == "chatgpt:g-1")
        #expect(chat.title == "Grocery list")
        #expect(chat.messages.map(\.role) == ["user", "assistant"])
        #expect(chat.messages.map(\.text) == ["Make me a grocery list", "Eggs, milk, Dove soap"])
    }

    @Test func handlesByteOrderMarkAndWrapperObject() throws {
        var bom = Data([0xEF, 0xBB, 0xBF])
        bom.append(SampleExport.data(#"{"conversations": \#(SampleExport.claudeConversations)}"#))
        let chats = try ConversationReader(data: bom, fileLabel: "conversations.json").readAll()
        #expect(chats.count == 2)
    }

    @Test func namesTheFieldsOfAnUnknownFormat() {
        let json = #"[{"id": 1, "question": "hi", "answer": "hello"}]"#
        #expect(throws: ExportImportError.unrecognizedConversations(file: "conversations.json", fieldsFound: ["answer", "id", "question"])) {
            try ConversationReader(data: SampleExport.data(json), fileLabel: "conversations.json").readAll()
        }
    }

    @Test func reportsACutOffFile() throws {
        let full = SampleExport.claudeConversations
        let cut = String(full.prefix(full.count / 2))
        let reader = try ConversationReader(data: SampleExport.data(cut), fileLabel: "conversations.json")
        do {
            _ = try reader.readAll()
            Issue.record("Expected an error for a truncated file")
        } catch let error as ExportImportError {
            guard case let .invalidJSON(file, detail) = error else {
                Issue.record("Wrong error: \(error)")
                return
            }
            #expect(file == "conversations.json")
            #expect(detail.contains("ends in the middle"))
            #expect(error.localizedDescription.contains("downloading the export again"))
        }
    }

    @Test func rejectsAFileThatIsNotAList() {
        #expect(throws: ExportImportError.notAList(file: "x.json")) {
            try ConversationReader(data: SampleExport.data(#""just a string""#), fileLabel: "x.json")
        }
    }

    @Test func streamsManyChatsInBatchesAndSkipsJunkEntries() throws {
        var parts: [String] = []
        for i in 0 ..< 120 {
            parts.append(#"{"uuid":"id-\#(i)","name":"Chat \#(i)","created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z","chat_messages":[{"sender":"human","text":"Hello \#(i) with a ] and a \"quote\" and {brace}"}]}"#)
        }
        parts.insert("42", at: 50)
        parts.append(#"{"uuid":"empty","chat_messages":[]}"#)
        let json = "[\n" + parts.joined(separator: ",\n") + "\n]\n"

        let reader = try ConversationReader(data: SampleExport.data(json), fileLabel: "conversations.json")
        var total = 0
        var batches = 0
        while true {
            let batch = try reader.nextBatch(maxCount: 25)
            if batch.isEmpty { break }
            #expect(batch.count <= 25)
            total += batch.count
            batches += 1
        }
        #expect(total == 120)
        #expect(batches == 5)
        #expect(reader.unrecognizedCount == 1)
        #expect(reader.emptyCount == 1)
        #expect(reader.fractionRead == 1)
    }

    @Test func emptyArrayIsFine() throws {
        let chats = try ConversationReader(data: SampleExport.data("  [ ]  "), fileLabel: "conversations.json").readAll()
        #expect(chats.isEmpty)
    }
}

// MARK: - Scanner

@Suite struct JSONArrayScannerTests {
    @Test func splitsTopLevelElementsWithNestedStringsAndEscapes() throws {
        let json = #"[ {"a":"x,]}\"y"}, [1,[2]], "s\\", 3.5, null ]"#
        let data = SampleExport.data(json)
        var scanner = try JSONArrayScanner(data: data)
        var pieces: [String] = []
        while let range = try scanner.nextElement() {
            pieces.append(String(decoding: data[range], as: UTF8.self))
        }
        #expect(pieces == [#"{"a":"x,]}\"y"}"#, "[1,[2]]", #""s\\""#, "3.5", "null"])
        #expect(scanner.isFinished)
    }

    @Test func worksOnADataSlice() throws {
        let whole = SampleExport.data("xx[1,2]")
        let slice = whole[whole.startIndex + 2 ..< whole.endIndex]
        var scanner = try JSONArrayScanner(data: slice)
        var values: [String] = []
        while let range = try scanner.nextElement() {
            values.append(String(decoding: slice[range], as: UTF8.self))
        }
        #expect(values == ["1", "2"])
    }
}

// MARK: - Memories and projects

@Suite struct MemoryAndProjectTests {
    @Test func readsClaudeMemoryLayoutWithoutPathsOrTimestamps() {
        let facts = ExportParser.memories(from: SampleExport.data(SampleExport.memories))
        #expect(facts.contains("Bryan is a network engineer at a logistics company."))
        #expect(facts.contains("Lives in Kentucky"))
        #expect(facts.contains("Drinks Dunkin' butter pecan coffee"))
        #expect(facts.contains("Building an iOS assistant called Nexus."))
        #expect(facts.contains("Uses a Flipper Zero"))
        #expect(!facts.contains { $0.contains("/memories/") })
        #expect(!facts.contains { $0.contains("2026-11-01") })
        #expect(!facts.contains { $0.contains("acct-123") })
        #expect(!facts.contains("Work context"))
        #expect(!facts.contains { $0.hasPrefix("title:") })
    }

    @Test func readsAPlainListAndDedupes() {
        let json = #"["Prefers short replies", "prefers short replies.", "Has a cat named Piper"]"#
        #expect(ExportParser.memories(from: SampleExport.data(json)) == ["Prefers short replies", "Has a cat named Piper"])
    }

    @Test func readsProjectsListAndSkipsEmptyOnes() {
        let projects = ExportParser.projects(from: SampleExport.data(SampleExport.projects))
        #expect(projects == [
            ImportedProject(name: "Nexus App", description: "iOS assistant", instructions: "Use SwiftUI.",
                            docs: [ImportedProjectDoc(name: "spec.md", content: "Voice first.")]),
        ])
    }

    @Test func readsASingleProjectFile() {
        let json = #"{"name": "Homelab", "description": "NAS build", "docs": [{"file_name": "parts.md", "content": "8 bays"}]}"#
        let projects = ExportParser.projects(from: SampleExport.data(json))
        #expect(projects.count == 1)
        #expect(projects.first?.docs.first?.name == "parts.md")
    }
}

// MARK: - Dates and file roles

@Suite struct DateAndRoleTests {
    @Test func parsesTheDateShapesExportsUse() throws {
        let expected = Date(timeIntervalSince1970: 1_763_652_130.123)
        for value in ["2025-11-20T15:22:10.123456Z", "2025-11-20T15:22:10.123+00:00", "2025-11-20T15:22:10.1230Z"] {
            let parsed = try #require(ExportParser.date(value), "\(value)")
            #expect(abs(parsed.timeIntervalSince(expected)) < 0.001, "\(value)")
        }
        #expect(ExportParser.date("2025-11-20T15:22:10Z") != nil)
        #expect(ExportParser.date(1_763_652_130.0) != nil)
        #expect(ExportParser.date(1_763_652_130_000.0)?.timeIntervalSince1970 == 1_763_652_130)
        #expect(ExportParser.date("not a date") == nil)
    }

    @Test(arguments: [
        ("conversations.json", ExportFileRole.conversations),
        ("data-2026/conversations.json", .conversations),
        ("conversations-003.json", .conversations),
        ("memories.json", .memories),
        ("memories/memories.json", .memories),
        ("projects.json", .projects),
        ("projects/nexus-app.json", .projects),
        ("light_metadata/login_history.json", .ignored),
        ("users.json", .ignored),
        ("frames/abc/artifact.json", .ignored),
        ("__MACOSX/._conversations.json", .ignored),
        ("design_chats.json", .unknown),
        ("part-2.zip", .archive),
        ("readme.txt", .ignored),
    ])
    func classifiesExportPaths(path: String, role: ExportFileRole) {
        #expect(ExportFileRole.classify(path: path) == role)
    }

    @Test func sniffsUnknownFiles() {
        #expect(ExportFileRole.sniff(SampleExport.data(SampleExport.claudeConversations)) == .conversations)
        #expect(ExportFileRole.sniff(SampleExport.data(SampleExport.memories)) == .memories)
        #expect(ExportFileRole.sniff(SampleExport.data(SampleExport.projects)) == .projects)
        #expect(ExportFileRole.sniff(SampleExport.data(#"{"theme": "dark"}"#)) == .ignored)
    }
}

// MARK: - Zip and locator

/// Builds small zip files for tests.
enum TestZip {
    struct Item {
        let name: String
        let data: Data
        var deflated: Data? = nil
    }

    static func make(_ items: [Item], zip64Sizes: Bool = false) -> Data {
        var out = Data()
        var central = Data()
        for item in items {
            let payload = item.deflated ?? item.data
            let method: UInt16 = item.deflated == nil ? 0 : 8
            let name = Data(item.name.utf8)
            let offset = UInt32(out.count)

            out.le32(0x0403_4B50); out.le16(20); out.le16(0); out.le16(method); out.le16(0); out.le16(0)
            out.le32(0); out.le32(UInt32(payload.count)); out.le32(UInt32(item.data.count))
            out.le16(UInt16(name.count)); out.le16(0)
            out.append(name); out.append(payload)

            var extra = Data()
            if zip64Sizes {
                extra.le16(0x0001); extra.le16(16)
                extra.le64(UInt64(item.data.count)); extra.le64(UInt64(payload.count))
            }
            central.le32(0x0201_4B50); central.le16(20); central.le16(20); central.le16(0); central.le16(method)
            central.le16(0); central.le16(0); central.le32(0)
            central.le32(zip64Sizes ? 0xFFFF_FFFF : UInt32(payload.count))
            central.le32(zip64Sizes ? 0xFFFF_FFFF : UInt32(item.data.count))
            central.le16(UInt16(name.count)); central.le16(UInt16(extra.count)); central.le16(0)
            central.le16(0); central.le16(0); central.le32(0); central.le32(offset)
            central.append(name); central.append(extra)
        }
        let cdOffset = UInt32(out.count)
        out.append(central)
        out.le32(0x0605_4B50); out.le16(0); out.le16(0)
        out.le16(UInt16(items.count)); out.le16(UInt16(items.count))
        out.le32(UInt32(central.count)); out.le32(cdOffset); out.le16(0)
        return out
    }
}

private extension Data {
    mutating func le16(_ v: UInt16) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func le32(_ v: UInt32) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func le64(_ v: UInt64) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
}

@Suite struct ZipAndLocatorTests {
    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-import-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func readsStoredEntries() throws {
        let zip = try ZipReader(data: TestZip.make([.init(name: "a/conversations.json", data: SampleExport.data("[]"))]))
        #expect(zip.entryNames() == ["a/conversations.json"])
        #expect(try zip.extract("a/conversations.json") == SampleExport.data("[]"))
    }

    @Test func readsZip64ExtraWithOnlyTheSizes() throws {
        // The offset fits in 32 bits, so the extra field holds just the two sizes. The old reader rejected this.
        let body = SampleExport.data(SampleExport.memories)
        let zip = try ZipReader(data: TestZip.make([.init(name: "memories.json", data: body)], zip64Sizes: true))
        let entry = try #require(zip.entries.first)
        #expect(entry.uncompressedSize == UInt64(body.count))
        #expect(entry.localHeaderOffset == 0)
        #expect(try zip.extract("memories.json") == body)
    }

    @Test func extractsToAFile() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Data(repeating: 0x41, count: 3 * 1024 * 1024 + 17)
        let zip = try ZipReader(data: TestZip.make([.init(name: "big.json", data: body)]))
        let out = dir.appendingPathComponent("big.json")
        try zip.extract(try #require(zip.entries.first), to: out)
        #expect(try Data(contentsOf: out) == body)
    }

    @Test func rejectsAFileThatIsNotAZip() {
        #expect(throws: ZipReaderError.invalidArchive) {
            try ZipReader(data: SampleExport.data("definitely not a zip file at all"))
        }
    }

    #if canImport(Compression)
    @Test func inflatesDeflatedEntries() throws {
        let body = SampleExport.data(String(repeating: SampleExport.claudeConversations, count: 20))
        let deflated = try (body as NSData).compressed(using: .zlib) as Data
        let zip = try ZipReader(data: TestZip.make([.init(name: "conversations.json", data: body, deflated: deflated)]))
        #expect(try zip.extract("conversations.json") == body)

        let truncated = TestZip.make([.init(name: "conversations.json", data: body, deflated: deflated.prefix(deflated.count / 2))])
        #expect(throws: ZipReaderError.corruptEntry("conversations.json")) {
            try ZipReader(data: truncated).extract("conversations.json")
        }
    }
    #endif

    @Test func findsPiecesAcrossSplitZipsAndFolders() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let part1 = dir.appendingPathComponent("data-batch-0000.zip")
        try TestZip.make([
            .init(name: "conversations.json", data: SampleExport.data(SampleExport.claudeConversations)),
            .init(name: "light_metadata/login_history.json", data: SampleExport.data("[]")),
        ]).write(to: part1)

        let part2 = dir.appendingPathComponent("data-batch-0001.zip")
        try TestZip.make([
            .init(name: "memories/memories.json", data: SampleExport.data(SampleExport.memories)),
            .init(name: "projects/nexus.json", data: SampleExport.data(#"{"name":"Nexus","prompt_template":"Be brief."}"#)),
        ]).write(to: part2)

        let folder = dir.appendingPathComponent("chatgpt-export", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try SampleExport.data(SampleExport.chatGPTConversations).write(to: folder.appendingPathComponent("conversations.json"))

        let located = try ExportLocator.locate([part1, part2, folder])
        defer { located.cleanup() }

        #expect(located.conversations.count == 2)
        #expect(located.memories.count == 1)
        #expect(located.projects.count == 1)
        #expect(located.conversations.first?.label == "conversations.json (in data-batch-0000.zip)")
        #expect(!located.labels.contains { $0.contains("login_history") })

        let claude = try ConversationReader(url: located.conversations[0].url, fileLabel: "c").readAll()
        #expect(claude.count == 2)
        let projects = ExportParser.projects(from: try Data(contentsOf: located.projects[0].url))
        #expect(projects.first?.instructions == "Be brief.")
    }

    @Test func explainsWhatItSawWhenNothingUsefulIsThere() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let zipURL = dir.appendingPathComponent("data-batch-0002.zip")
        try TestZip.make([.init(name: "light_metadata/users.json", data: SampleExport.data("[]"))]).write(to: zipURL)

        let located = try ExportLocator.locate([zipURL])
        defer { located.cleanup() }
        #expect(located.isEmpty)
        let message = ExportImportError.nothingFound(filesSeen: located.filesSeen).localizedDescription
        #expect(message.contains("users.json"))
        #expect(message.contains("select all of them"))
    }
}
