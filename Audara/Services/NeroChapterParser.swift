import Foundation

/// Parses Nero-style chapter lists (`chpl`) out of MP4/M4A/M4B containers.
///
/// AVFoundation only surfaces chapters that are backed by a real text track
/// referenced via `tref`/`chap`. A large share of audiobooks in the wild —
/// Audible/AAX conversions, ffmpeg-muxed M4B, `m4b-tool` output — instead store
/// their chapter list *only* in a `moov/udta/chpl` atom. Those files report zero
/// chapter metadata groups and appear to have no chapters at all.
///
/// This parser reads `chpl` directly so those books still get chapter
/// navigation. It reads the container's atom tree rather than scanning for the
/// four-byte tag, so it cannot be fooled by `chpl` appearing inside audio data.
enum NeroChapterParser {

    struct Chapter {
        /// Offset from the start of the file.
        let time: TimeInterval
        /// Title as stored, or `nil` when the entry has no usable title.
        /// Untitled entries are common: many converters write timings only.
        let title: String?
    }

    /// `chpl` timestamps are expressed in 100-nanosecond units.
    private static let timescale: TimeInterval = 10_000_000

    /// Upper bound on entries, guarding against a corrupt count driving a huge
    /// allocation. Real audiobooks land far below this.
    private static let maxChapterCount = 10_000

    /// Reads the chapter list from `url`, or returns `nil` when the file has no
    /// `chpl` atom or it cannot be parsed. Never throws: a malformed atom is a
    /// "no chapters" answer, not an error worth failing playback over.
    ///
    /// Safe to call off the main thread; it reads only the container's header
    /// region, not the audio payload.
    static func parseChapters(at url: URL) -> [Chapter]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd(), fileSize > 0 else { return nil }
        guard let body = findChapterListAtom(in: handle, fileSize: fileSize) else { return nil }
        return decodeChapterList(body)
    }

    // MARK: - Atom traversal

    private struct Atom {
        let type: String
        let payloadOffset: UInt64
        let payloadSize: UInt64
    }

    /// Walks `moov` → `udta` → `chpl` and returns the `chpl` payload.
    private static func findChapterListAtom(in handle: FileHandle, fileSize: UInt64) -> Data? {
        guard let moov = findAtom(named: "moov", in: handle, from: 0, to: fileSize) else { return nil }
        let moovEnd = moov.payloadOffset + moov.payloadSize
        guard let udta = findAtom(named: "udta", in: handle, from: moov.payloadOffset, to: moovEnd) else { return nil }
        let udtaEnd = udta.payloadOffset + udta.payloadSize
        guard let chpl = findAtom(named: "chpl", in: handle, from: udta.payloadOffset, to: udtaEnd) else { return nil }

        // A chapter list is metadata; a multi-megabyte one means a malformed
        // header, so refuse to read it into memory.
        guard chpl.payloadSize > 0, chpl.payloadSize <= 4_000_000 else { return nil }

        try? handle.seek(toOffset: chpl.payloadOffset)
        return try? handle.read(upToCount: Int(chpl.payloadSize))
    }

    /// Scans sibling atoms in `[start, end)` for one matching `name`.
    private static func findAtom(named name: String, in handle: FileHandle, from start: UInt64, to end: UInt64) -> Atom? {
        var offset = start

        while offset + 8 <= end {
            try? handle.seek(toOffset: offset)
            guard let header = try? handle.read(upToCount: 8), header.count == 8 else { return nil }

            var size = UInt64(header.beU32(at: 0))
            let type = String(decoding: header[header.startIndex + 4 ..< header.startIndex + 8], as: UTF8.self)
            var headerSize: UInt64 = 8

            if size == 1 {
                // 64-bit extended size follows the header.
                guard let ext = try? handle.read(upToCount: 8), ext.count == 8 else { return nil }
                size = ext.beU64(at: 0)
                headerSize = 16
            } else if size == 0 {
                // Runs to the end of the enclosing container.
                size = end - offset
            }

            // Reject sizes that can't hold a header or that overrun the parent,
            // which would otherwise loop forever or read out of bounds.
            guard size >= headerSize, offset + size <= end else { return nil }

            if type == name {
                return Atom(
                    type: type,
                    payloadOffset: offset + headerSize,
                    payloadSize: size - headerSize
                )
            }

            offset += size
        }

        return nil
    }

    // MARK: - chpl decoding

    /// Decodes a `chpl` payload.
    ///
    /// Layout: a 4-byte version/flags word, then entries of an 8-byte timestamp
    /// and a length-prefixed UTF-8 title. Version 1 inserts a 4-byte reserved
    /// field and uses a 1-byte count; version 0 has no reserved field. Writers
    /// disagree on the header, so the count is validated against the payload and
    /// the parse falls back to reading entries until the data runs out.
    private static func decodeChapterList(_ body: Data) -> [Chapter]? {
        guard body.count > 5 else { return nil }

        let version = body[body.startIndex]
        var cursor = 4

        var declaredCount: Int?
        if version == 1 {
            guard body.count > cursor + 4 else { return nil }
            cursor += 4                                  // reserved
            guard body.count > cursor else { return nil }
            declaredCount = Int(body[body.startIndex + cursor])
            cursor += 1
        }

        var chapters = decodeEntries(body, from: cursor, limit: declaredCount)

        // Some version-1 writers store a count that doesn't match what follows
        // (a 1-byte field cannot express more than 255 chapters). If the
        // declared count came up short but entries remain, re-read unbounded.
        if let declared = declaredCount, chapters.count == declared {
            let unbounded = decodeEntries(body, from: cursor, limit: nil)
            if unbounded.count > chapters.count {
                chapters = unbounded
            }
        }

        return chapters.isEmpty ? nil : chapters
    }

    private static func decodeEntries(_ body: Data, from start: Int, limit: Int?) -> [Chapter] {
        var chapters: [Chapter] = []
        var cursor = start
        let base = body.startIndex

        while cursor + 9 <= body.count {
            if let limit, chapters.count >= limit { break }
            if chapters.count >= maxChapterCount { break }

            let rawTime = body.beU64(at: base + cursor)
            cursor += 8

            let titleLength = Int(body[base + cursor])
            cursor += 1

            guard cursor + titleLength <= body.count else { break }

            let titleData = body[base + cursor ..< base + cursor + titleLength]
            cursor += titleLength

            let time = TimeInterval(rawTime) / timescale
            guard time.isFinite, time >= 0 else { continue }

            let decoded = String(decoding: titleData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            chapters.append(Chapter(time: time, title: decoded.isEmpty ? nil : decoded))
        }

        return chapters
    }
}

// MARK: - Big-endian reads

private extension Data {
    func beU32(at index: Index) -> UInt32 {
        var value: UInt32 = 0
        for offset in 0 ..< 4 {
            value = (value << 8) | UInt32(self[index + offset])
        }
        return value
    }

    func beU64(at index: Index) -> UInt64 {
        var value: UInt64 = 0
        for offset in 0 ..< 8 {
            value = (value << 8) | UInt64(self[index + offset])
        }
        return value
    }
}
