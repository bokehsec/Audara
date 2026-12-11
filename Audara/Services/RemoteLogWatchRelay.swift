import Foundation

/// One line of the Watch's diagnostic log, as written by the Watch's `DiagnosticLogStore`:
/// `<ISO-8601 time> [LEVEL] [category] message`.
struct RemoteLogWatchLine: Equatable {
    var time: String
    var level: RemoteLogLevel
    var category: String
    var message: String
}

/// Hands each line of the Watch's diagnostic log to remote logging once.
///
/// The iPhone receives the Watch log as snapshots: each is the newest slice (at most
/// `WatchDiagnosticLogSnapshot.defaultMaxBytes`) of the Watch's rolling buffer and mostly
/// repeats the previous one. The relay remembers the newest line time it has passed on and the
/// lines at exactly that time, so a later snapshot yields only what is new. Lines the Watch
/// wrote and then trimmed between two snapshots are never seen; the relay cannot recover them.
/// DEBUG lines are not relayed, matching what the iPhone itself sends.
final class RemoteLogWatchRelay: @unchecked Sendable {
    private struct State: Codable {
        var time: String?
        var seen: [String] = []
    }

    private let lock = NSLock()
    private let stateFile: URL

    init(stateFile: URL) {
        self.stateFile = stateFile
    }

    /// Lines in `snapshot` not passed on before, oldest first. Advances the relay's position,
    /// so call it only when the lines will be delivered to the uploader.
    func newLines(in snapshot: String) -> [RemoteLogWatchLine] {
        lock.withLock {
            let parsed = Self.parse(snapshot)
            guard let newest = parsed.map(\.line.time).max() else { return [] }
            var state = loadState()
            let seen = Set(state.seen)
            var result: [RemoteLogWatchLine] = []
            for entry in parsed {
                if let mark = state.time {
                    if entry.line.time < mark { continue }
                    if entry.line.time == mark && seen.contains(entry.fingerprint) { continue }
                }
                if entry.relayed { result.append(entry.line) }
            }
            let atNewest = parsed.filter { $0.line.time == newest }.map(\.fingerprint)
            if let mark = state.time, mark > newest {
                // The Watch's clock moved back or its log was cleared; don't move backwards.
                return result
            }
            state.seen = state.time == newest ? Array(seen.union(atNewest)) : Array(Set(atNewest))
            state.time = newest
            saveState(state)
            return result
        }
    }

    /// Forget the position, e.g. when the person discards unsent logs.
    func reset() {
        lock.withLock { try? FileManager.default.removeItem(at: stateFile) }
    }

    // MARK: Parsing

    struct ParsedEntry {
        var line: RemoteLogWatchLine
        /// DEBUG lines are parsed (they still advance the position) but not relayed.
        var relayed: Bool
        var fingerprint: String
    }

    static func parse(_ snapshot: String) -> [ParsedEntry] {
        var entries: [ParsedEntry] = []
        for raw in snapshot.split(separator: "\n", omittingEmptySubsequences: true) {
            if let parsed = parseLine(raw) {
                entries.append(parsed)
            } else if var last = entries.popLast() {
                // A message that itself contained a newline continues on the next line.
                last.line.message += "\n" + raw
                last.fingerprint = fingerprint(last.line)
                entries.append(last)
            }
            // Text before the first timestamped line (the "earlier bytes omitted" marker) is dropped.
        }
        return entries
    }

    private static func parseLine(_ raw: Substring) -> ParsedEntry? {
        guard let space = raw.firstIndex(of: " ") else { return nil }
        let time = String(raw[..<space])
        guard time.count <= 40, timeParser.date(from: time) != nil else { return nil }
        var rest = raw[raw.index(after: space)...]
        guard let levelText = bracketed(&rest), let categoryText = bracketed(&rest) else { return nil }
        let level: RemoteLogLevel?
        switch levelText.uppercased() {
        case "ERROR": level = .error
        case "WARN", "WARNING": level = .warn
        case "INFO": level = .info
        default: level = nil
        }
        let line = RemoteLogWatchLine(
            time: time,
            level: level ?? .info,
            category: categoryText,
            message: String(rest)
        )
        return ParsedEntry(line: line, relayed: level != nil, fingerprint: fingerprint(line))
    }

    /// Reads `[text] ` from the front of `rest`.
    private static func bracketed(_ rest: inout Substring) -> String? {
        guard rest.first == "[", let close = rest.firstIndex(of: "]") else { return nil }
        let value = String(rest[rest.index(after: rest.startIndex)..<close])
        rest = rest[rest.index(after: close)...]
        if rest.first == " " { rest = rest.dropFirst() }
        return value
    }

    /// Stable across launches (unlike `Hasher`): FNV-1a 64 over the line's content.
    static func fingerprint(_ line: RemoteLogWatchLine) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(line.level.rawValue)|\(line.category)|\(line.message)".utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    private static let timeParser: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    // MARK: State

    private func loadState() -> State {
        guard let data = try? Data(contentsOf: stateFile),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return state
    }

    private func saveState(_ state: State) {
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateFile, options: .atomic)
        }
    }
}
