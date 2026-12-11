import Foundation

/// Live transport taps (play/pause/skip/seek) made while the iPhone is momentarily unreachable.
/// Pure value type: the view model owns one timer and passes `now` in, so rules are unit-testable.
struct HeldTransportQueue {
    struct Entry {
        let message: [String: Any]
        let heldAt: TimeInterval
    }

    static let window: TimeInterval = 5
    static let maxCount = 5
    private static let playStateActions: Set<String> = ["play", "pause", "playPause"]

    private(set) var entries: [Entry] = []

    var isEmpty: Bool { entries.isEmpty }

    /// Holds a command. A play/pause/playPause replaces any held one (latest intent wins),
    /// and two that cancel out (pause then play, or two toggles) leave nothing held, since the
    /// phone is still in the state it was before either tap. Beyond `maxCount` the oldest
    /// skip/seek is dropped. Messages are stored untouched, so their original "timestamp" is kept.
    mutating func hold(_ message: [String: Any], now: TimeInterval) {
        let action = message["action"] as? String ?? ""
        if Self.playStateActions.contains(action) {
            let held = entries.first { Self.playStateActions.contains($0.message["action"] as? String ?? "") }
            entries.removeAll { Self.playStateActions.contains($0.message["action"] as? String ?? "") }
            if let heldAction = held?.message["action"] as? String, Self.cancels(heldAction, action) { return }
        }
        entries.append(Entry(message: message, heldAt: now))
        while entries.count > Self.maxCount {
            if let idx = entries.firstIndex(where: { !Self.playStateActions.contains($0.message["action"] as? String ?? "") }) {
                entries.remove(at: idx)
            } else {
                entries.removeFirst()
            }
        }
    }

    /// Removes everything. `ready` are still inside their window (tap order); `expired` are not
    /// and must never be sent.
    mutating func drain(now: TimeInterval) -> (ready: [[String: Any]], expired: [[String: Any]]) {
        var ready: [[String: Any]] = []
        var expired: [[String: Any]] = []
        for entry in entries {
            if now - entry.heldAt >= Self.window { expired.append(entry.message) } else { ready.append(entry.message) }
        }
        entries.removeAll()
        return (ready, expired)
    }

    /// Removes and returns only the entries whose window has passed.
    mutating func removeExpired(now: TimeInterval) -> [[String: Any]] {
        let expired = entries.filter { now - $0.heldAt >= Self.window }.map(\.message)
        entries.removeAll { now - $0.heldAt >= Self.window }
        return expired
    }

    private static func cancels(_ first: String, _ second: String) -> Bool {
        switch (first, second) {
        case ("play", "pause"), ("pause", "play"), ("playPause", "playPause"): return true
        default: return false
        }
    }

    mutating func removeAll() -> [[String: Any]] {
        let all = entries.map(\.message)
        entries.removeAll()
        return all
    }
}
