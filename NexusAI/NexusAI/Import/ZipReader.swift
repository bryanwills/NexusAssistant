import Foundation
#if canImport(Compression)
import Compression
#endif

// MARK: - Errors

nonisolated enum ZipReaderError: LocalizedError, Equatable {
    case invalidArchive
    case entryNotFound(String)
    case unsupportedCompression(UInt16)
    case decompressionFailed
    case corruptEntry(String)

    var errorDescription: String? {
        switch self {
        case .invalidArchive: "The file is not a valid ZIP archive. It may not have finished downloading."
        case let .entryNotFound(name): "ZIP entry not found: \(name)"
        case let .unsupportedCompression(m): "Unsupported compression method \(m)."
        case .decompressionFailed: "Failed to decompress a ZIP entry."
        case let .corruptEntry(name): "\(name) in the ZIP is damaged or cut off. Try downloading the export again."
        }
    }
}

// MARK: - ZipReader

/// Minimal ZIP reader: central directory (with ZIP64), stored and deflated entries.
/// Open big archives with `init(url:)` so the file is memory-mapped, and extract big entries with
/// `extract(_:to:)` so they stream to disk instead of into memory.
nonisolated struct ZipReader: Sendable {
    nonisolated struct Entry: Sendable, Equatable {
        let name: String
        let compressionMethod: UInt16
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let crc32: UInt32

        var isDirectory: Bool { name.hasSuffix("/") }
    }

    private let data: Data
    let entries: [Entry]

    init(data: Data) throws {
        self.data = data
        self.entries = try Self.parseCentralDirectory(data)
    }

    /// Memory-maps the archive so a multi-GB export doesn't have to fit in RAM.
    init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: [.mappedIfSafe]))
    }

    func entryNames() -> [String] {
        entries.map(\.name)
    }

    func entry(named name: String) -> Entry? {
        let normalized = Self.normalizeEntryName(name)
        return entries.first { Self.normalizeEntryName($0.name) == normalized }
    }

    /// Whole entry in memory. Fine for small files; use `extract(_:to:)` for big ones.
    func extract(_ name: String) throws -> Data {
        guard let entry = entry(named: name) else { throw ZipReaderError.entryNotFound(name) }
        return try extract(entry)
    }

    func extract(_ entry: Entry) throws -> Data {
        var output = Data()
        output.reserveCapacity(Int(clamping: min(entry.uncompressedSize, 64 * 1024 * 1024)))
        try stream(entry) { output.append($0) }
        return output
    }

    /// Streams the entry to `destination` in chunks, replacing any file already there.
    func extract(_ entry: Entry, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try stream(entry) { try handle.write(contentsOf: $0) }
    }

    // MARK: - Streaming

    private func stream(_ entry: Entry, into sink: (Data) throws -> Void) throws {
        let range = try payloadRange(entry)
        switch entry.compressionMethod {
        case 0:
            let chunk = 1 << 20
            var start = range.lowerBound
            while start < range.upperBound {
                let end = min(start + chunk, range.upperBound)
                try sink(data.subdata(in: start ..< end))
                start = end
            }
        case 8:
            try inflate(range, entryName: entry.name, sink: sink)
        default:
            throw ZipReaderError.unsupportedCompression(entry.compressionMethod)
        }
    }

    private func payloadRange(_ entry: Entry) throws -> Range<Data.Index> {
        guard entry.localHeaderOffset <= UInt64(Int.max) else { throw ZipReaderError.corruptEntry(entry.name) }
        let localOffset = Int(entry.localHeaderOffset)
        guard localOffset + 30 <= data.count,
              Self.readUInt32(data, localOffset) == 0x0403_4B50 else {
            throw ZipReaderError.corruptEntry(entry.name)
        }
        let fileNameLen = Int(Self.readUInt16(data, localOffset + 26))
        let extraLen = Int(Self.readUInt16(data, localOffset + 28))
        let dataStart = localOffset + 30 + fileNameLen + extraLen
        guard entry.compressedSize <= UInt64(data.count) else { throw ZipReaderError.corruptEntry(entry.name) }
        let dataEnd = dataStart + Int(entry.compressedSize)
        guard dataEnd <= data.count else { throw ZipReaderError.corruptEntry(entry.name) }
        return data.startIndex + dataStart ..< data.startIndex + dataEnd
    }

    #if canImport(Compression)
    private func inflate(_ range: Range<Data.Index>, entryName: String, sink: (Data) throws -> Void) throws {
        guard !range.isEmpty else { return }

        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(dst_ptr: dummy, dst_size: 0, src_ptr: UnsafePointer(dummy), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ZipReaderError.decompressionFailed
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 1 << 18
        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { outBuffer.deallocate() }

        let relativeStart = range.lowerBound - data.startIndex
        let count = range.count
        var finished = false

        // All work happens inside withUnsafeBytes so the source pointer stays valid for the whole decode.
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw ZipReaderError.decompressionFailed }
            stream.src_ptr = base + relativeStart
            stream.src_size = count
            var status = COMPRESSION_STATUS_OK
            repeat {
                stream.dst_ptr = outBuffer
                stream.dst_size = chunkSize
                let flags = stream.src_size == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                status = compression_stream_process(&stream, flags)
                if status == COMPRESSION_STATUS_ERROR { throw ZipReaderError.corruptEntry(entryName) }
                let produced = chunkSize - stream.dst_size
                if produced > 0 { try sink(Data(bytes: outBuffer, count: produced)) }
                // All input used, finalize requested, nothing more coming: the stream is cut off.
                if produced == 0, stream.src_size == 0, status == COMPRESSION_STATUS_OK, flags != 0 { break }
            } while status != COMPRESSION_STATUS_END
            finished = status == COMPRESSION_STATUS_END
        }
        guard finished else { throw ZipReaderError.corruptEntry(entryName) }
    }
    #else
    private func inflate(_ range: Range<Data.Index>, entryName: String, sink: (Data) throws -> Void) throws {
        throw ZipReaderError.unsupportedCompression(8)
    }
    #endif

    // MARK: - Central directory

    private static func parseCentralDirectory(_ data: Data) throws -> [Entry] {
        guard let eocdOffset = findEndOfCentralDirectory(in: data) else {
            throw ZipReaderError.invalidArchive
        }
        let (totalEntries, cdSize, cdOffset) = try parseEOCD(data: data, offset: eocdOffset)
        guard cdOffset <= UInt64(data.count), cdSize <= UInt64(data.count) else { throw ZipReaderError.invalidArchive }

        var result: [Entry] = []
        result.reserveCapacity(Int(min(totalEntries, 10_000)))

        var pos = Int(cdOffset)
        let cdEnd = pos + Int(cdSize)
        guard cdEnd <= data.count else { throw ZipReaderError.invalidArchive }

        var parsed: UInt64 = 0
        while pos + 46 <= cdEnd, parsed < totalEntries {
            guard readUInt32(data, pos) == 0x0201_4B50 else { break }

            let compressionMethod = readUInt16(data, pos + 10)
            let crc32 = readUInt32(data, pos + 16)
            var compressedSize = UInt64(readUInt32(data, pos + 20))
            var uncompressedSize = UInt64(readUInt32(data, pos + 24))
            let fileNameLen = Int(readUInt16(data, pos + 28))
            let extraLen = Int(readUInt16(data, pos + 30))
            let commentLen = Int(readUInt16(data, pos + 32))
            var localHeaderOffset = UInt64(readUInt32(data, pos + 42))

            let nameStart = pos + 46
            let extraStart = nameStart + fileNameLen
            let next = extraStart + extraLen + commentLen
            guard next <= data.count else { break }
            defer {
                pos = next
                parsed += 1
            }

            let nameData = data.subdata(in: data.startIndex + nameStart ..< data.startIndex + extraStart)
            guard let name = String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1) else {
                continue
            }
            if name.hasPrefix("__MACOSX/") { continue }

            if extraLen > 0 {
                applyZip64Extra(
                    data: data,
                    range: extraStart ..< extraStart + extraLen,
                    uncompressedSize: &uncompressedSize,
                    compressedSize: &compressedSize,
                    localHeaderOffset: &localHeaderOffset
                )
            }

            result.append(Entry(
                name: name,
                compressionMethod: compressionMethod,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localHeaderOffset,
                crc32: crc32
            ))
        }

        return result
    }

    /// ZIP64 extra field (0x0001). It holds only the values that overflowed in the main record, always in this
    /// order: uncompressed size, compressed size, local header offset.
    private static func applyZip64Extra(
        data: Data,
        range: Range<Int>,
        uncompressedSize: inout UInt64,
        compressedSize: inout UInt64,
        localHeaderOffset: inout UInt64
    ) {
        let overflow: UInt64 = 0xFFFF_FFFF
        guard uncompressedSize == overflow || compressedSize == overflow || localHeaderOffset == overflow else { return }

        var offset = range.lowerBound
        while offset + 4 <= range.upperBound {
            let headerID = readUInt16(data, offset)
            let size = Int(readUInt16(data, offset + 2))
            let fieldStart = offset + 4
            let fieldEnd = fieldStart + size
            guard fieldEnd <= range.upperBound else { return }

            if headerID == 0x0001 {
                var cursor = fieldStart
                func next() -> UInt64? {
                    guard cursor + 8 <= fieldEnd else { return nil }
                    defer { cursor += 8 }
                    return readUInt64(data, cursor)
                }
                if uncompressedSize == overflow, let v = next() { uncompressedSize = v }
                if compressedSize == overflow, let v = next() { compressedSize = v }
                if localHeaderOffset == overflow, let v = next() { localHeaderOffset = v }
                return
            }
            offset = fieldEnd
        }
    }

    private static func findEndOfCentralDirectory(in data: Data) -> Int? {
        let minEOCD = 22
        guard data.count >= minEOCD else { return nil }
        let searchStart = max(0, data.count - 65_557)
        var i = data.count - minEOCD
        while i >= searchStart {
            if readUInt32(data, i) == 0x0605_4B50 { return i }
            i -= 1
        }
        return nil
    }

    private static func parseEOCD(data: Data, offset: Int) throws -> (totalEntries: UInt64, cdSize: UInt64, cdOffset: UInt64) {
        guard offset + 22 <= data.count else { throw ZipReaderError.invalidArchive }

        var totalEntries = UInt64(readUInt16(data, offset + 10))
        var cdSize = UInt64(readUInt32(data, offset + 12))
        var cdOffset = UInt64(readUInt32(data, offset + 16))

        let needsZip64 = totalEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF
        if needsZip64, let zip64 = parseZip64EndOfCentralDirectory(data: data, eocdOffset: offset) {
            totalEntries = zip64.totalEntries
            cdSize = zip64.cdSize
            cdOffset = zip64.cdOffset
        }
        return (totalEntries, cdSize, cdOffset)
    }

    private static func parseZip64EndOfCentralDirectory(data: Data, eocdOffset: Int)
        -> (totalEntries: UInt64, cdSize: UInt64, cdOffset: UInt64)? {
        guard eocdOffset >= 20 else { return nil }
        let locatorOffset = eocdOffset - 20
        guard readUInt32(data, locatorOffset) == 0x0706_4B50 else { return nil }

        let recordOffset = readUInt64(data, locatorOffset + 8)
        guard data.count >= 56, recordOffset <= UInt64(data.count - 56) else { return nil }
        let start = Int(recordOffset)
        guard readUInt32(data, start) == 0x0606_4B50 else { return nil }

        return (readUInt64(data, start + 32), readUInt64(data, start + 40), readUInt64(data, start + 48))
    }

    // MARK: - Helpers

    private static func normalizeEntryName(_ name: String) -> String {
        name.replacingOccurrences(of: "\\", with: "/")
    }

    private static func readUInt16(_ data: Data, _ offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, _ offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func readUInt64(_ data: Data, _ offset: Int) -> UInt64 {
        UInt64(readUInt32(data, offset)) | (UInt64(readUInt32(data, offset + 4)) << 32)
    }
}
