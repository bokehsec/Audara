//
//  StorytellerZip.swift
//  Audara
//
//  Minimal ZIP reading for Storyteller downloads (ST-04):
//  - the audiobook package (`format=audiobook-rpf`): stored audio entries plus manifest;
//  - readaloud EPUB media overlays, read remotely by byte range (ST-03R).
//  Supports stored and deflated entries and ZIP64 records. Rejects unsafe paths and
//  symlinks, and verifies CRC-32 on everything it extracts.
//

import Foundation

struct ZipEntry: Equatable {
    let name: String
    /// 0 = stored, 8 = deflate.
    let method: UInt16
    let crc32: UInt32
    let compressedSize: Int64
    let uncompressedSize: Int64
    let localHeaderOffset: Int64
    let isSymlink: Bool

    var isDirectory: Bool { name.hasSuffix("/") }
}

enum ZipError: Error, Equatable {
    case notAZip
    /// The central directory lies outside the bytes provided; fetch this range and retry.
    case needsRange(start: Int64, end: Int64)
    case truncated
    case unsafePath(String)
    case unsupportedMethod(UInt16)
    case crcMismatch(String)
    case entryTooLarge(String)
    case inflateFailed(String)
}

enum ZipDirectory {
    /// Parses the central directory from the last bytes of an archive.
    /// `tail` holds bytes `[tailOffset, totalSize)`.
    static func entries(tail: Data, tailOffset: Int64, totalSize: Int64) throws -> [ZipEntry] {
        let bytes = [UInt8](tail)
        guard let eocd = lastIndex(of: 0x06054b50, in: bytes, minimumTrailing: 22) else { throw ZipError.notAZip }

        var entryCount = Int64(le16(bytes, eocd + 10))
        var cdSize = Int64(le32(bytes, eocd + 12))
        var cdOffset = Int64(le32(bytes, eocd + 16))

        // ZIP64: the locator sits immediately before the classic EOCD.
        if eocd >= 20, le32(bytes, eocd - 20) == 0x07064b50 {
            let zip64EOCDOffset = Int64(le64(bytes, eocd - 20 + 8))
            let local = Int(zip64EOCDOffset - tailOffset)
            guard local >= 0 else { throw ZipError.needsRange(start: zip64EOCDOffset, end: totalSize - 1) }
            guard local + 56 <= bytes.count, le32(bytes, local) == 0x06064b50 else { throw ZipError.notAZip }
            entryCount = Int64(le64(bytes, local + 32))
            cdSize = Int64(le64(bytes, local + 40))
            cdOffset = Int64(le64(bytes, local + 48))
        }

        guard cdOffset >= tailOffset else {
            throw ZipError.needsRange(start: cdOffset, end: totalSize - 1)
        }
        var cursor = Int(cdOffset - tailOffset)
        let end = cursor + Int(cdSize)
        guard end <= bytes.count else { throw ZipError.truncated }

        var entries: [ZipEntry] = []
        entries.reserveCapacity(Int(max(0, entryCount)))
        while cursor + 46 <= end, le32(bytes, cursor) == 0x02014b50 {
            let method = le16(bytes, cursor + 10)
            let crc = le32(bytes, cursor + 16)
            var compressed = Int64(le32(bytes, cursor + 20))
            var uncompressed = Int64(le32(bytes, cursor + 24))
            let nameLength = Int(le16(bytes, cursor + 28))
            let extraLength = Int(le16(bytes, cursor + 30))
            let commentLength = Int(le16(bytes, cursor + 32))
            let externalAttributes = le32(bytes, cursor + 38)
            var localOffset = Int64(le32(bytes, cursor + 42))
            let nameStart = cursor + 46
            guard nameStart + nameLength + extraLength <= bytes.count else { throw ZipError.truncated }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLength)], as: UTF8.self)

            // ZIP64 extended information extra field (0x0001).
            var extra = nameStart + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let id = le16(bytes, extra)
                let size = Int(le16(bytes, extra + 2))
                if id == 0x0001 {
                    var p = extra + 4
                    if uncompressed == 0xFFFF_FFFF, p + 8 <= extra + 4 + size { uncompressed = Int64(le64(bytes, p)); p += 8 }
                    if compressed == 0xFFFF_FFFF, p + 8 <= extra + 4 + size { compressed = Int64(le64(bytes, p)); p += 8 }
                    if localOffset == 0xFFFF_FFFF, p + 8 <= extra + 4 + size { localOffset = Int64(le64(bytes, p)) }
                }
                extra += 4 + size
            }

            let unixMode = (externalAttributes >> 16) & 0xF000
            entries.append(ZipEntry(
                name: name, method: method, crc32: crc,
                compressedSize: compressed, uncompressedSize: uncompressed,
                localHeaderOffset: localOffset, isSymlink: unixMode == 0xA000
            ))
            cursor = extraEnd + commentLength
        }
        return entries
    }

    /// Length of the local file header (30 + name + extra) at the start of `header`.
    static func localHeaderLength(_ header: Data) throws -> Int {
        let bytes = [UInt8](header.prefix(30))
        guard bytes.count == 30, le32(bytes, 0) == 0x04034b50 else { throw ZipError.truncated }
        return 30 + Int(le16(bytes, 26)) + Int(le16(bytes, 28))
    }

    /// Decodes an entry's payload (bytes after the local header) and verifies its CRC.
    static func decode(_ payload: Data, entry: ZipEntry) throws -> Data {
        let data: Data
        switch entry.method {
        case 0:
            data = payload.prefix(Int(entry.uncompressedSize))
        case 8:
            guard let inflated = try? (payload.prefix(Int(entry.compressedSize)) as NSData).decompressed(using: .zlib) else {
                throw ZipError.inflateFailed(entry.name)
            }
            data = inflated as Data
        default:
            throw ZipError.unsupportedMethod(entry.method)
        }
        guard CRC32.checksum(data) == entry.crc32 else { throw ZipError.crcMismatch(entry.name) }
        return data
    }

    /// Rejects absolute paths, parent traversal, backslashes, and symlinks.
    static func safeRelativePath(_ entry: ZipEntry) throws -> String {
        let name = entry.name
        if entry.isSymlink || name.hasPrefix("/") || name.contains("\\") || name.contains("\0") {
            throw ZipError.unsafePath(name)
        }
        let parts = name.split(separator: "/", omittingEmptySubsequences: true)
        if parts.contains("..") || parts.isEmpty { throw ZipError.unsafePath(name) }
        return parts.joined(separator: "/")
    }

    // MARK: - Byte helpers

    static func le16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
    static func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
    }
    static func le64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(le32(b, i)) | UInt64(le32(b, i + 4)) << 32 }

    private static func lastIndex(of signature: UInt32, in bytes: [UInt8], minimumTrailing: Int) -> Int? {
        guard bytes.count >= minimumTrailing else { return nil }
        var i = bytes.count - minimumTrailing
        let floor = max(0, bytes.count - minimumTrailing - 65_535)
        while i >= floor {
            if le32(bytes, i) == signature { return i }
            i -= 1
        }
        return nil
    }
}

/// A ZIP archive on disk.
final class ZipFileReader {
    let url: URL
    let entries: [ZipEntry]
    private let handle: FileHandle

    init(url: URL) throws {
        self.url = url
        handle = try FileHandle(forReadingFrom: url)
        let size = Int64(try handle.seekToEnd())
        let tailLength = min(size, 1_048_576)
        try handle.seek(toOffset: UInt64(size - tailLength))
        let tail = try handle.read(upToCount: Int(tailLength)) ?? Data()
        do {
            entries = try ZipDirectory.entries(tail: tail, tailOffset: size - tailLength, totalSize: size)
        } catch ZipError.needsRange(let start, _) {
            try handle.seek(toOffset: UInt64(start))
            let more = try handle.read(upToCount: Int(size - start)) ?? Data()
            entries = try ZipDirectory.entries(tail: more, tailOffset: start, totalSize: size)
        }
    }

    deinit { try? handle.close() }

    /// Reads a small entry fully into memory (manifests). Refuses large entries.
    func data(for entry: ZipEntry, limit: Int64 = 32 * 1_048_576) throws -> Data {
        guard entry.uncompressedSize <= limit, entry.compressedSize <= limit else { throw ZipError.entryTooLarge(entry.name) }
        let start = try payloadOffset(entry)
        try handle.seek(toOffset: UInt64(start))
        let payload = try handle.read(upToCount: Int(entry.compressedSize)) ?? Data()
        guard payload.count == Int(entry.compressedSize) else { throw ZipError.truncated }
        return try ZipDirectory.decode(payload, entry: entry)
    }

    /// Streams a stored entry to `destination`, verifying CRC-32. Deflated entries go
    /// through memory and are capped by `data(for:)`.
    func extract(_ entry: ZipEntry, to destination: URL) throws {
        _ = try ZipDirectory.safeRelativePath(entry)
        if entry.method != 0 {
            try data(for: entry).write(to: destination, options: .atomic)
            return
        }
        let start = try payloadOffset(entry)
        try handle.seek(toOffset: UInt64(start))
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var remaining = entry.compressedSize
        var crc = CRC32()
        while remaining > 0 {
            let chunk = try handle.read(upToCount: Int(min(remaining, 4 * 1_048_576))) ?? Data()
            guard !chunk.isEmpty else { throw ZipError.truncated }
            crc.update(chunk)
            try output.write(contentsOf: chunk)
            remaining -= Int64(chunk.count)
        }
        guard crc.value == entry.crc32 else {
            try? FileManager.default.removeItem(at: destination)
            throw ZipError.crcMismatch(entry.name)
        }
    }

    private func payloadOffset(_ entry: ZipEntry) throws -> Int64 {
        try handle.seek(toOffset: UInt64(entry.localHeaderOffset))
        let header = try handle.read(upToCount: 30) ?? Data()
        return entry.localHeaderOffset + Int64(try ZipDirectory.localHeaderLength(header))
    }
}

struct CRC32 {
    private(set) var value: UInt32 = 0

    private static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    mutating func update(_ data: Data) {
        var c = ~value
        data.withUnsafeBytes { raw in
            for byte in raw.bindMemory(to: UInt8.self) {
                c = Self.table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
            }
        }
        value = ~c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc = CRC32()
        crc.update(data)
        return crc.value
    }
}
