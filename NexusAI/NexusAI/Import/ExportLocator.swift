import Foundation

// Finds the useful pieces of an export in whatever the user picked: one or more zip parts, loose JSON files,
// or an unzipped folder. Big entries are streamed out of the zip to a private temp folder, never loaded whole.

nonisolated struct LocatedFile: Sendable, Equatable {
    /// Name shown to the user, e.g. "conversations.json (in data-2026-11-30-batch-0000.zip)".
    let label: String
    let url: URL
    let size: Int
}

nonisolated struct LocatedExport: Sendable {
    var conversations: [LocatedFile] = []
    var memories: [LocatedFile] = []
    var projects: [LocatedFile] = []
    /// Every file name looked at, for the "nothing found" error.
    var filesSeen: [String] = []
    let workDirectory: URL

    var isEmpty: Bool { conversations.isEmpty && memories.isEmpty && projects.isEmpty }

    var labels: [String] { (conversations + memories + projects).map(\.label) }

    func cleanup() {
        try? FileManager.default.removeItem(at: workDirectory)
    }
}

nonisolated enum ExportLocator {
    /// How deep to follow zips inside zips.
    static let maxArchiveDepth = 2
    /// Stops a folder with thousands of files from taking forever.
    static let maxFilesPerFolder = 20_000

    static func locate(_ urls: [URL], workDirectory: URL? = nil) throws -> LocatedExport {
        let work = workDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("NexusImport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        let builder = Builder(work: work)
        do {
            for url in urls {
                try builder.add(url: url, label: url.lastPathComponent, depth: 0)
            }
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw error
        }
        return builder.result
    }

    private nonisolated final class Builder {
        var result: LocatedExport
        private var counter = 0

        init(work: URL) {
            result = LocatedExport(workDirectory: work)
        }

        func add(url: URL, label: String, depth: Int) throws {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }
            if isDirectory.boolValue {
                try addFolder(url)
                return
            }
            addLooseFile(url, path: label, depth: depth)
        }

        private func addFolder(_ folder: URL) throws {
            let keys: [URLResourceKey] = [.isRegularFileKey]
            guard let enumerator = FileManager.default.enumerator(
                at: folder,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { return }

            let base = folder.standardizedFileURL.path
            var seen = 0
            for case let file as URL in enumerator {
                guard (try? file.resourceValues(forKeys: Set(keys)))?.isRegularFile == true else { continue }
                seen += 1
                if seen > ExportLocator.maxFilesPerFolder { break }
                var relative = file.standardizedFileURL.path
                if relative.hasPrefix(base) { relative = String(relative.dropFirst(base.count)) }
                relative = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                addLooseFile(file, path: folder.lastPathComponent + "/" + relative, depth: 0)
            }
        }

        private func addLooseFile(_ url: URL, path: String, depth: Int) {
            let role = ExportFileRole.classify(path: path)
            let name = url.lastPathComponent
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0

            switch role {
            case .archive:
                result.filesSeen.append(name)
                guard depth < ExportLocator.maxArchiveDepth else { return }
                addArchiveIgnoringErrorsIfNested(url, name: name, depth: depth)
            case .conversations, .memories, .projects:
                result.filesSeen.append(name)
                record(LocatedFile(label: name, url: url, size: size), role: role)
            case .unknown:
                result.filesSeen.append(name)
                guard size <= ExportFileRole.sniffLimitBytes,
                      let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return }
                let sniffed = ExportFileRole.sniff(data)
                record(LocatedFile(label: name, url: url, size: size), role: sniffed)
            case .ignored:
                if url.pathExtension.lowercased() == "json" { result.filesSeen.append(name) }
            }
        }

        private func addArchiveIgnoringErrorsIfNested(_ url: URL, name: String, depth: Int) {
            do {
                try addArchive(url, name: name, depth: depth)
            } catch {
                // A damaged zip shouldn't sink the other parts. The "nothing found" error lists what was seen.
                result.filesSeen.append("\(name) (couldn't be opened: \(error.localizedDescription))")
            }
        }

        private func addArchive(_ url: URL, name: String, depth: Int) throws {
            let zip: ZipReader
            do {
                zip = try ZipReader(url: url)
            } catch {
                throw ExportImportError.unreadableArchive(file: name, detail: error.localizedDescription)
            }

            for entry in zip.entries where !entry.isDirectory {
                let role = ExportFileRole.classify(path: entry.name)
                let entryName = (entry.name as NSString).lastPathComponent
                let label = "\(entryName) (in \(name))"

                switch role {
                case .ignored:
                    if entryName.lowercased().hasSuffix(".json") { result.filesSeen.append(label) }
                    continue
                case .unknown where entry.uncompressedSize > UInt64(ExportFileRole.sniffLimitBytes):
                    result.filesSeen.append(label)
                    continue
                case .archive where depth + 1 >= ExportLocator.maxArchiveDepth:
                    result.filesSeen.append(label)
                    continue
                default:
                    result.filesSeen.append(label)
                }

                let destination = nextTempURL(for: entryName)
                do {
                    try zip.extract(entry, to: destination)
                } catch {
                    result.filesSeen.append("\(label) (couldn't be unpacked: \(error.localizedDescription))")
                    continue
                }
                let size = Int(clamping: entry.uncompressedSize)

                switch role {
                case .archive:
                    addArchiveIgnoringErrorsIfNested(destination, name: entryName, depth: depth + 1)
                case .unknown:
                    guard let data = try? Data(contentsOf: destination, options: [.mappedIfSafe]) else { continue }
                    record(LocatedFile(label: label, url: destination, size: size), role: ExportFileRole.sniff(data))
                default:
                    record(LocatedFile(label: label, url: destination, size: size), role: role)
                }
            }
        }

        private func record(_ file: LocatedFile, role: ExportFileRole) {
            switch role {
            case .conversations: result.conversations.append(file)
            case .memories: result.memories.append(file)
            case .projects: result.projects.append(file)
            case .archive, .ignored, .unknown: break
            }
        }

        private func nextTempURL(for name: String) -> URL {
            counter += 1
            let safe = name.replacingOccurrences(of: "/", with: "_")
            return result.workDirectory.appendingPathComponent("\(counter)-\(safe)")
        }
    }
}
