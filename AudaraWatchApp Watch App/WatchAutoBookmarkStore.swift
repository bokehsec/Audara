import Foundation

/// Device-local rolling safety net for playback positions on the Watch.
///
/// Mirrors the iPhone's auto-bookmark behaviour: keeps up to `maxCount` positions per audiobook —
/// one "live" slot that tracks the current position, plus frozen "before you moved" recovery points
/// captured just before a manual scrub. Stored entirely in UserDefaults on the Watch and never
/// synced to the phone, so it can't clutter the user's manual bookmarks on either device.
@MainActor
final class WatchAutoBookmarkStore {
    static let shared = WatchAutoBookmarkStore()

    /// Maximum auto-bookmarks kept per audiobook (1 live + up to 2 frozen).
    static let maxCount = 3

    /// Minimum position change (seconds) before the live slot is re-written. Skips no-op writes.
    private static let minDelta: Double = 1.0

    private let defaults = UserDefaults.standard

    /// The id of the current live slot per audiobook. When a scrub freezes the live slot, the
    /// entry is cleared so the next update starts a fresh slot.
    private var liveIDByBook: [UUID: UUID] = [:]
    private var lastPositionByBook: [UUID: Double] = [:]

    private func key(for bookId: UUID) -> String { "auto_bookmarks_\(bookId.uuidString)" }

    // MARK: - Read

    /// Auto-saved positions for a book, newest first.
    func autoBookmarks(for bookId: UUID) -> [WatchBookmark] {
        guard let raw = defaults.array(forKey: key(for: bookId)) as? [[String: Any]] else { return [] }
        return raw
            .map { WatchBookmark(from: $0) }
            .sorted { $0.createdDate > $1.createdDate }
    }

    // MARK: - Write

    /// Updates the live slot in place (or creates it). Called periodically during local playback
    /// and on pause/stop. Skips writes when the position hasn't meaningfully advanced.
    func upsert(position: Double, for bookId: UUID) {
        guard position > 0 else { return }

        if liveIDByBook[bookId] != nil,
           let last = lastPositionByBook[bookId],
           abs(position - last) < Self.minDelta {
            return
        }

        var records = loadRaw(for: bookId)
        let now = Date().timeIntervalSince1970
        let title = "Last Played – \(Self.formatTime(position))"

        if let liveID = liveIDByBook[bookId],
           let idx = records.firstIndex(where: { ($0["id"] as? String) == liveID.uuidString }) {
            records[idx]["position"] = position
            records[idx]["createdDate"] = now
            records[idx]["title"] = title
        } else {
            let newID = UUID()
            liveIDByBook[bookId] = newID
            records.append([
                "id": newID.uuidString,
                "title": title,
                "note": "",
                "position": position,
                "createdDate": now
            ])
        }

        lastPositionByBook[bookId] = position
        saveRaw(prune(records, protecting: liveIDByBook[bookId]), for: bookId)
    }

    /// Freezes the current live slot as a recovery point and starts a fresh slot on the next
    /// update. Called right before a manual scrub in local mode.
    func freeze(for bookId: UUID) {
        guard liveIDByBook[bookId] != nil else { return }
        liveIDByBook[bookId] = nil
        lastPositionByBook[bookId] = nil
        saveRaw(prune(loadRaw(for: bookId), protecting: nil), for: bookId)
    }

    /// Forgets in-memory live tracking when switching away from a book (does not delete stored slots).
    func resetLiveTracking(for bookId: UUID) {
        liveIDByBook[bookId] = nil
        lastPositionByBook[bookId] = nil
    }

    /// Deletes a single auto-bookmark by id. If it was the live slot, live tracking is cleared so
    /// the next update starts a fresh slot.
    func delete(id: UUID, for bookId: UUID) {
        var records = loadRaw(for: bookId)
        records.removeAll { ($0["id"] as? String) == id.uuidString }
        saveRaw(records, for: bookId)
        if liveIDByBook[bookId] == id {
            liveIDByBook[bookId] = nil
            lastPositionByBook[bookId] = nil
        }
    }

    func clear(for bookId: UUID) {
        defaults.removeObject(forKey: key(for: bookId))
        resetLiveTracking(for: bookId)
    }

    // MARK: - Helpers

    private func loadRaw(for bookId: UUID) -> [[String: Any]] {
        defaults.array(forKey: key(for: bookId)) as? [[String: Any]] ?? []
    }

    private func saveRaw(_ records: [[String: Any]], for bookId: UUID) {
        defaults.set(records, forKey: key(for: bookId))
    }

    /// Keeps only the newest `maxCount` records by createdDate; the protected (live) id is always kept.
    private func prune(_ records: [[String: Any]], protecting: UUID?) -> [[String: Any]] {
        guard records.count > Self.maxCount else { return records }
        let sorted = records.sorted {
            ($0["createdDate"] as? Double ?? 0) > ($1["createdDate"] as? Double ?? 0)
        }
        var kept: [[String: Any]] = []
        var slotsRemaining = protecting != nil ? Self.maxCount - 1 : Self.maxCount
        for record in sorted {
            let recordID = record["id"] as? String
            if let protecting, recordID == protecting.uuidString {
                kept.append(record) // live slot always survives
            } else if slotsRemaining > 0 {
                slotsRemaining -= 1
                kept.append(record)
            }
        }
        return kept
    }

    private static func formatTime(_ time: Double) -> String {
        let hours = Int(time) / 3600
        let minutes = Int(time) / 60 % 60
        let seconds = Int(time) % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }
}
