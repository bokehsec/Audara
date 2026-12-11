import Foundation

/// Lightweight persistence for per-book snapshots on the Watch
/// Stores JSON dictionaries compatible with WatchAudiobook(from:)
final class WatchPersistenceManager {
    static let shared = WatchPersistenceManager()

    private let fileManager = FileManager.default
    private let baseDir: URL
    private let indexURL: URL

    private init() {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        baseDir = docs.appendingPathComponent("BookCache", isDirectory: true)
        indexURL = baseDir.appendingPathComponent("index.json")
        try? fileManager.createDirectory(at: baseDir, withIntermediateDirectories: true)
    }

    // MARK: - Public API

    func saveSnapshot(_ book: WatchAudiobook) {
        let dict = buildBookDictionary(book)
        writeJSON(dict, for: book.id)
        updateIndex(for: book)
    }
    
    func saveSnapshotAsync(_ book: WatchAudiobook) async {
        let dict = buildBookDictionary(book)
        await Task.detached {
            self.writeJSON(dict, for: book.id)
            self.updateIndex(for: book)
        }.value
    }
    
    private func buildBookDictionary(_ book: WatchAudiobook) -> [String: Any] {
        var dict: [String: Any] = [
            "id": book.id.uuidString,
            "title": book.title as Any,
            "author": book.author as Any,
            "duration": book.duration,
            "isCompleted": book.isCompleted
        ]
        if let d = book.lastPlayedDate { dict["lastPlayedDate"] = d.timeIntervalSince1970 }
        if let d = book.dateAdded { dict["dateAdded"] = d.timeIntervalSince1970 }

        if !book.chapters.isEmpty {
            dict["chapters"] = book.chapters.map { ch in
                [
                    "id": ch.id.uuidString,
                    "title": ch.title,
                    "startTime": ch.startTime,
                    "duration": ch.duration
                ]
            }
        }
        if book.hasBookmarkPayload || !book.bookmarks.isEmpty {
            dict["bookmarks"] = book.bookmarks.map { bm in
                [
                    "id": bm.id.uuidString,
                    "title": bm.title,
                    "note": bm.note,
                    "position": bm.position,
                    "createdDate": bm.createdDate.timeIntervalSince1970
                ]
            }
        }
        if !book.segments.isEmpty {
            dict["segments"] = book.segments.map { s in
                var segment: [String: Any] = [
                    "id": s.id.uuidString,
                    "segmentIndex": s.segmentIndex,
                    "title": s.title as Any,
                    "startTime": s.startTime,
                    "duration": s.duration,
                    "fileSize": s.fileSize,
                    "isChapterBased": s.isChapterBased,
                    "chapterTitle": s.chapterTitle as Any
                ]
                if let checksum = s.checksum, !checksum.isEmpty {
                    segment["checksum"] = checksum
                }
                return segment
            }
        }
        if let art = book.artwork, !art.isEmpty {
            dict["artwork"] = art.base64EncodedString()
        }
        
        return dict
    }

    func loadSnapshot(id: UUID) -> WatchAudiobook? {
        guard let dict = readJSON(for: id) else { return nil }
        return WatchAudiobook(from: dict)
    }

    // Merge bookmarks for a given book id with an additional bookmark, then persist.
    func appendBookmark(_ bm: WatchBookmark, toBookId id: UUID) {
        let existing = loadSnapshot(id: id)
        let base = existing ?? WatchAudiobook(id: id, title: nil, author: nil, duration: 0)
        var updatedBookmarks = base.bookmarks
        updatedBookmarks.append(bm)
        let merged = WatchAudiobook(
            id: base.id,
            title: base.title,
            author: base.author,
            coverImageData: base.artwork,
            duration: base.duration,
            chapters: base.chapters,
            bookmarks: updatedBookmarks,
            segments: base.segments,
            dateAdded: base.dateAdded,
            lastPlayedDate: base.lastPlayedDate,
            hasSegments: base.hasSegments,
            hasBookmarkPayload: true,
            isCompleted: base.isCompleted
        )
        saveSnapshot(merged)
    }

    /// True when `incoming` and `existing` describe the same split of an audiobook.
    ///
    /// Two manifests belong to the same generation when every index they share carries the
    /// same segment id. A single disagreement means the phone re-split the book and
    /// regenerated segment ids, so the two sets describe different audio entirely.
    static func segmentsShareGeneration(
        incoming: [WatchAudioSegment],
        existing: [WatchAudioSegment]
    ) -> Bool {
        guard !existing.isEmpty, !incoming.isEmpty else { return true }
        let existingByIndex = Dictionary(
            existing.map { ($0.segmentIndex, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for segment in incoming {
            guard let match = existingByIndex[segment.segmentIndex] else { continue }
            // A segment with no known id says nothing about which generation it belongs to,
            // so it can't be evidence of a re-split.
            guard segment.hasKnownID, match.hasKnownID else { continue }
            if match.id != segment.id { return false }
        }
        return true
    }

    // Update only segments for a given book id, then persist.
    //
    // Within one generation this fills gaps by index (a partial manifest must not erase
    // segments it simply didn't mention). Across generations — the phone re-split the book —
    // merging by index would splice the two together, leaving the old generation's segments
    // at any index the new manifest doesn't cover. That chimera describes no real split, and
    // because it is persisted here it survives relaunch and makes every file on disk fail its
    // identity check. So a re-split replaces the stored segments outright.
    func mergeSegments(_ segs: [WatchAudioSegment], for id: UUID) {
        guard !segs.isEmpty else { return }
        let existing = loadSnapshot(id: id)
        let base = existing ?? WatchAudiobook(id: id, title: nil, author: nil, duration: 0)

        let mergedSegs: [WatchAudioSegment]
        if Self.segmentsShareGeneration(incoming: segs, existing: base.segments) {
            // Prefer incoming segments by index; keep existing if index missing
            var byIndex: [Int: WatchAudioSegment] = [:]
            for s in base.segments { byIndex[s.segmentIndex] = s }
            for s in segs { byIndex[s.segmentIndex] = s }
            mergedSegs = byIndex.values.sorted { $0.segmentIndex < $1.segmentIndex }
        } else {
            mergedSegs = segs.sorted { $0.segmentIndex < $1.segmentIndex }
        }
        let merged = WatchAudiobook(
            id: base.id,
            title: base.title,
            author: base.author,
            coverImageData: base.artwork,
            duration: base.duration,
            chapters: base.chapters,
            bookmarks: base.bookmarks,
            segments: mergedSegs,
            dateAdded: base.dateAdded,
            lastPlayedDate: base.lastPlayedDate,
            hasSegments: base.hasSegments,
            hasBookmarkPayload: base.hasBookmarkPayload,
            isCompleted: base.isCompleted
        )
        saveSnapshot(merged)
    }

    // MARK: - Private helpers

    private func path(for id: UUID) -> URL {
        return baseDir.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    private func writeJSON(_ dict: [String: Any], for id: UUID) {
        do {
            let data = try JSONSerialization.data(withJSONObject: dict, options: [])
            try data.write(to: path(for: id), options: .atomic)
        } catch {
            #if DEBUG
            print("⌚❌ Failed to write snapshot for \(id): \(error.localizedDescription)")
            #endif
        }
    }

    private func readJSON(for id: UUID) -> [String: Any]? {
        do {
            let data = try Data(contentsOf: path(for: id))
            let obj = try JSONSerialization.jsonObject(with: data, options: [])
            return obj as? [String: Any]
        } catch {
            return nil
        }
    }

    private func updateIndex(for book: WatchAudiobook) {
        var index = (try? Data(contentsOf: indexURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        // Minimal entry for quick UI or future list usage
        let entry: [String: Any] = [
            "id": book.id.uuidString,
            "title": book.title ?? "",
            "author": book.author ?? "",
            "duration": book.duration,
            "updatedAt": Date().timeIntervalSince1970
        ]
        index.removeAll { ($0["id"] as? String) == book.id.uuidString }
        index.append(entry)
        do {
            let data = try JSONSerialization.data(withJSONObject: index, options: [])
            try data.write(to: indexURL, options: .atomic)
        } catch {
            // Index write failures are non-fatal
        }
    }
}
