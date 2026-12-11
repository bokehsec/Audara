import Foundation

// Structured performance and error telemetry on the opt-in remote log channel (kinds
// `perf`, `metrics` and `diagnostic`). Nothing here is collected or sent unless the
// person turned Remote Logging on, and nothing changes how the app behaves.

/// What a structured remote entry holds. Plain log lines omit the kind.
enum RemoteRecordKind: String, Codable {
    /// A closed timing window (aggregated per operation) or a MetricKit daily usage report.
    case perf
    /// MetricKit daily fields: memory, launch/resume/hang histograms, hitches, exit reasons.
    case metrics
    /// A MetricKit crash, hang, CPU-exception, disk-write-exception or slow-launch report.
    case diagnostic
}

enum PerformanceOutcome: String, Codable, CaseIterable {
    /// Finished normally.
    case success
    /// The person moved on first (left the screen, picked another item).
    case cancelled
    /// Ended in an error (load failed, player item failed).
    case failure
    /// No answer within the window it was given.
    case incomplete
    /// Playback did not start within its window (audio start timeout).
    case timeout
}

/// Fixed operation vocabulary. No titles, ids, URLs or other free text ever become an operation
/// name; signpost intervals use their `StaticString` names, which are code identifiers.
enum PerformanceOperationName {
    // Startup
    static let appLaunch = "app.launch"
    static let appFirstFrame = "app.firstFrame"
    // Switching between items: tap until the player shows the item / can play it.
    static let itemShownPodcast = "item.shown.podcast"
    static let itemShownAudiobook = "item.shown.audiobook"
    static let itemReadyPodcast = "item.ready.podcast"
    static let itemReadyAudiobook = "item.ready.audiobook"
    // Artwork
    static let artworkDecodeMain = "artwork.decodeMain"
    static let artworkDecode = "artwork.decode"
    static let artworkRemote = "artwork.remote"
    // Feed refresh
    static let podcastRefresh = "podcast.refresh"
    static let podcastRefreshAll = "podcast.refreshAll"

    static func tab(_ name: String) -> String { "tab." + name }
    static func screen(_ name: String) -> String { "screen." + name }
    static func interaction(_ name: String) -> String { "interaction." + name }

    /// What the collector and the reports can carry safely.
    static func isValid(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 64 else { return false }
        return name.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "." || $0 == "_" || $0 == "-"
        }
    }
}

// MARK: - Report shape (`PerformanceReport`, schema 1)

struct PerformanceHistogram: Codable, Equatable {
    /// Inclusive upper bounds in seconds; the final bucket is > 60 s. Collector reports merge
    /// histograms bucket by bucket.
    static let bounds: [Double] = [0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 5, 10, 60]
    var buckets = [Int](repeating: 0, count: bounds.count + 1)

    mutating func add(_ seconds: Double) {
        buckets[Self.bounds.firstIndex(where: { seconds <= $0 }) ?? Self.bounds.count] += 1
    }
}

struct PerformanceOperationSummary: Codable, Equatable {
    var operation: String
    var coverage = "native"
    var count = 0
    var outcomes: [String: Int] = [:]
    var histogram = PerformanceHistogram()
    var work: [String: Int64] = [:]
    var durationSamples = 0
    var resourceSampleEvery = 16
    /// Audara additions (the shared histogram is coarse for UI work): exact total and slowest
    /// duration, and how many calls exceeded the operation's budget.
    var totalMs: Double = 0
    var maxMs: Double = 0
    var overBudget = 0
    var budgetSamples = 0

    init(operation: String) { self.operation = operation }

    var meanMs: Double { durationSamples > 0 ? totalMs / Double(durationSamples) : 0 }
}

struct PerformanceEnvironment: Codable, Equatable {
    var platform: String
    var osVersion: String?
    var deviceModel: String?
    var appVersion: String?
    var build: String?
    var provenance: String
    var sourceRevision: String? = nil
    var activeScreen: String? = nil
    var activeActivities: [String]? = nil
}

struct PerformanceMetricValue: Codable, Equatable {
    var value: Double?
    var unit: String
    var availability: String

    init(_ value: Double?, unit: String) {
        self.value = value
        self.unit = unit
        availability = value == nil ? "missing" : "available"
    }
}

struct PerformanceReport: Codable, Equatable {
    static let schemaVersion = 1
    static let instrumentationVersion = 2
    var schema = schemaVersion
    var instrumentation = instrumentationVersion
    var id = UUID()
    /// `activity` (a timing window) or `metrickit` (a daily OS usage report).
    var source: String
    var identity: String
    var begin: Date
    var end: Date
    var received = Date()
    var environment: PerformanceEnvironment
    var mixedBuilds = false
    var partial = true
    var metrics: [String: PerformanceMetricValue] = [:]
    var operations: [PerformanceOperationSummary] = []
    var dropped: [String: Int] = [:]
    var contextSeconds: [String: Double] = [:]
    var openSpans = 0
}

// MARK: - Aggregation

/// Accumulates timings per operation into one window, closed every few minutes and when the app
/// leaves the screen. Recording is a lock and a dictionary update: safe on any thread, including
/// the main thread during scrolling. Memory is bounded by the operation cap.
final class PerformanceAggregator: @unchecked Sendable {
    static let maximumOperations = 64

    private let lock = NSLock()
    private var windowStart: Date
    private var operations: [String: PerformanceOperationSummary] = [:]
    private var context: [String: Double] = [:]
    private var dropped: [String: Int] = [:]

    init(now: Date = Date()) { windowStart = now }

    func record(
        _ operation: String,
        seconds: Double,
        outcome: PerformanceOutcome = .success,
        items: Int? = nil,
        budgetMs: Double? = nil,
        includeDuration: Bool = true,
        work: [String: Int64] = [:]
    ) {
        guard PerformanceOperationName.isValid(operation) else {
            lock.withLock { dropped["invalidPayload", default: 0] += 1 }
            return
        }
        let duration = seconds.isFinite ? max(0, seconds) : 0
        let milliseconds = duration * 1000
        lock.withLock {
            var summary: PerformanceOperationSummary
            if let existing = operations[operation] {
                summary = existing
            } else {
                guard operations.count < Self.maximumOperations else {
                    dropped["capacity", default: 0] += 1
                    return
                }
                summary = PerformanceOperationSummary(operation: operation)
            }
            summary.count += 1
            summary.outcomes[outcome.rawValue, default: 0] += 1
            if includeDuration {
                summary.durationSamples += 1
                summary.histogram.add(duration)
                summary.totalMs += milliseconds
                summary.maxMs = max(summary.maxMs, milliseconds)
                if let budgetMs {
                    summary.budgetSamples += 1
                    if milliseconds > budgetMs { summary.overBudget += 1 }
                }
            }
            if let items, items > 0 { summary.work["items", default: 0] += Int64(items) }
            let allowed: Set<String> = ["mainCalls", "backgroundCalls", "backgroundCrossings", "cacheHits", "cacheMisses", "episodes", "podcasts", "decodedBytes", "pixelWidth", "pixelHeight"]
            for (key, value) in work where allowed.contains(key) && value >= 0 {
                summary.work[key, default: 0] += value
            }
            operations[operation] = summary
        }
    }

    /// Adds time spent in a context (`foreground`, `background`, `audio`).
    func addContext(_ name: String, seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        lock.withLock { context[name, default: 0] += seconds }
    }

    var isEmpty: Bool { lock.withLock { operations.isEmpty && dropped.isEmpty } }

    /// Closes the window and returns it, or nil when it holds nothing worth sending (no timings,
    /// no losses and under a second of context time). A new window starts either way.
    func drain(now: Date = Date(), environment: PerformanceEnvironment) -> PerformanceReport? {
        let (start, ops, ctx, lost) = lock.withLock { () -> (Date, [PerformanceOperationSummary], [String: Double], [String: Int]) in
            let result = (windowStart, Array(operations.values), context, dropped)
            windowStart = now
            operations.removeAll(keepingCapacity: true)
            context.removeAll()
            dropped.removeAll()
            return result
        }
        guard !ops.isEmpty || !lost.isEmpty || ctx.values.reduce(0, +) >= 1 else { return nil }
        var report = PerformanceReport(
            source: "activity",
            identity: UUID().uuidString.lowercased(),
            begin: start,
            end: max(now, start),
            environment: environment
        )
        report.operations = ops.sorted { $0.operation < $1.operation }
        report.contextSeconds = ctx
        report.dropped = lost
        return report
    }

    func reset(now: Date = Date()) {
        lock.withLock {
            windowStart = now
            operations.removeAll()
            context.removeAll()
            dropped.removeAll()
        }
    }

    /// One readable line for the log viewer: the slowest operations by mean, with
    /// exact mean and max (the collector's `perf` table shows histogram bucket bounds only).
    static func summary(of report: PerformanceReport, limit: Int = 6) -> String {
        let minutes = Int(report.end.timeIntervalSince(report.begin) / 60)
        let calls = report.operations.reduce(0) { $0 + $1.count }
        let failures = report.operations.reduce(0) { $0 + ($1.outcomes[PerformanceOutcome.failure.rawValue] ?? 0) }
        var parts = ["perf activity window \(minutes)m", "\(report.operations.count) operations", "\(calls) calls"]
        if failures > 0 { parts.append("\(failures) failed") }
        let incomplete = report.operations.reduce(0) { $0 + ($1.outcomes["incomplete"] ?? 0) }
        if incomplete > 0 { parts.append("\(incomplete) incomplete") }
        let slowest = report.operations
            .filter { $0.durationSamples > 0 }
            .sorted { $0.meanMs > $1.meanMs }
            .prefix(limit)
            .map { "\($0.operation) n=\($0.count) mean=\(Int($0.meanMs.rounded()))ms max=\(Int($0.maxMs.rounded()))ms" }
        if !slowest.isEmpty { parts.append("slowest: " + slowest.joined(separator: "; ")) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - MetricKit records

/// One MetricKit histogram bucket, durations in seconds.
struct RemoteHistogramBucket: Codable, Equatable {
    var start: Double
    var end: Double
    var count: Int
}

/// Daily MetricKit fields. Missing is nil, never 0.
struct RemoteMetricExtras: Codable, Equatable {
    var identity: String
    var begin: Date
    var end: Date
    var appVersion: String?
    var build: String?
    var os: String?
    var device: String?
    var peakMemoryBytes: Double?
    var averageSuspendedMemoryBytes: Double?
    var timeToFirstDraw: [RemoteHistogramBucket] = []
    var optimizedTimeToFirstDraw: [RemoteHistogramBucket] = []
    var resumeTime: [RemoteHistogramBucket] = []
    var hangTime: [RemoteHistogramBucket] = []
    var scrollHitchTimeRatio: Double?
    var averagePixelLuminance: Double?
    var foregroundExits: [String: Int] = [:]
    var backgroundExits: [String: Int] = [:]

    var summary: String {
        var parts = ["metrics daily build \(build ?? "?")"]
        if let peakMemoryBytes { parts.append("peak memory \(Int(peakMemoryBytes / 1_048_576)) MB") }
        let launches = timeToFirstDraw.reduce(0) { $0 + $1.count }
        if launches > 0 { parts.append("\(launches) launches") }
        let hangs = hangTime.reduce(0) { $0 + $1.count }
        if hangs > 0 { parts.append("\(hangs) hangs") }
        if let scrollHitchTimeRatio { parts.append(String(format: "scroll hitch %.1f ms/s", scrollHitchTimeRatio)) }
        let abnormal = foregroundExits.filter { $0.key != "normal" }.values.reduce(0, +)
            + backgroundExits.filter { $0.key != "normal" }.values.reduce(0, +)
        if abnormal > 0 { parts.append("\(abnormal) abnormal exits") }
        return parts.joined(separator: ", ")
    }

    var hasAbnormalExits: Bool {
        foregroundExits.merging(backgroundExits, uniquingKeysWith: +)
            .contains { $0.key != "normal" && $0.value > 0 }
    }
}

/// Reduces a MetricKit call-stack tree to the attributed thread's frames (root first), keeping
/// only what `atos` needs. Portable so it is tested with fixture JSON.
enum RemoteDiagnosticStack {
    struct Frame: Codable, Equatable {
        var binary: String?
        var uuid: String?
        var offset: Int?
        var address: Int?
    }

    static func attributedFrames(from json: Data, limit: Int = 128) -> [Frame] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]]
        else { return [] }
        let chosen = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks.first
        guard let roots = chosen?["callStackRootFrames"] as? [[String: Any]] else { return [] }
        var frames: [Frame] = []
        // Per-thread trees are a single chain; for sampled trees follow the heaviest branch.
        var level = roots
        while frames.count < limit, let frame = level.max(by: { sampleCount($0) < sampleCount($1) }) {
            frames.append(Frame(
                binary: (frame["binaryName"] as? String).map { String($0.prefix(120)) },
                uuid: (frame["binaryUUID"] as? String).map { String($0.prefix(40)) },
                offset: frame["offsetIntoBinaryTextSegment"] as? Int,
                address: frame["address"] as? Int
            ))
            level = frame["subFrames"] as? [[String: Any]] ?? []
        }
        return frames
    }

    private static func sampleCount(_ frame: [String: Any]) -> Int {
        frame["sampleCount"] as? Int ?? 0
    }
}

/// A crash, hang, CPU-exception, disk-write-exception or slow-launch report from MetricKit.
struct RemoteDiagnostic: Codable, Equatable {
    enum Kind: String, Codable {
        case crash, hang, cpuException, diskWriteException, launch
    }

    var kind: Kind
    var begin: Date
    var end: Date
    var appVersion: String?
    var build: String?
    var os: String?
    var device: String?
    var exceptionType: Int?
    var exceptionCode: Int?
    var signal: Int?
    /// Redacted and truncated; may name a file or an Objective-C exception message.
    var terminationReason: String?
    var objcException: String?
    var hangSeconds: Double?
    var cpuSeconds: Double?
    var sampledSeconds: Double?
    var writtenBytes: Double?
    var launchSeconds: Double?
    var frames: [RemoteDiagnosticStack.Frame] = []

    init(kind: Kind, begin: Date, end: Date) {
        self.kind = kind
        self.begin = begin
        self.end = end
    }

    static func clean(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return String(RemoteLogRedactor.redact(text).prefix(1000))
    }

    var level: RemoteLogLevel { kind == .crash ? .error : .warn }

    var summary: String {
        var parts = ["\(kind.rawValue) build \(build ?? "?")"]
        if let exceptionType { parts.append("exception \(exceptionType)/\(exceptionCode ?? 0)") }
        if let signal { parts.append("signal \(signal)") }
        if let hangSeconds { parts.append(String(format: "hang %.1fs", hangSeconds)) }
        if let cpuSeconds { parts.append(String(format: "cpu %.0fs", cpuSeconds)) }
        if let writtenBytes { parts.append("wrote \(Int(writtenBytes / 1_048_576)) MB") }
        if let launchSeconds { parts.append(String(format: "launch %.1fs", launchSeconds)) }
        if let objcException { parts.append(String(objcException.prefix(160))) }
        if let frame = frames.first(where: { $0.binary?.hasPrefix("Audara") == true }) ?? frames.first,
           let binary = frame.binary {
            parts.append("at \(binary)+\(frame.offset ?? 0)")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Entry point

/// Every function is a constant-time no-op unless Remote Logging is on.
enum RemoteTelemetry {
    /// Largest structured detail kept with one entry (the collector's limit).
    static let maximumDetailBytes = 64 * 1024
    /// How often the timing window is closed while the app runs.
    static let windowSeconds: TimeInterval = 5 * 60
    /// Timings taken before the saved Remote Logging choice is read (launch, first frame) are
    /// held, at most this many, and kept only if it turns out to be on.
    static let pendingStartupLimit = 32

    static let aggregator = PerformanceAggregator()

    private static let lock = NSLock()
    private static var currentScreen: String?
    private static var refreshDepth = 0
    private static var playbackActive = false
    private static var configurationKnown = false
    private static var pendingStartup = 0

    static var isEnabled: Bool { RemoteLogUploader.phone.isEnabled }

    /// Records one timing. `budgetMs` counts calls slower than the operation's target.
    static func record(
        _ operation: String,
        seconds: Double,
        outcome: PerformanceOutcome = .success,
        items: Int? = nil,
        budgetMs: Double? = nil,
        includeDuration: Bool = true,
        work: [String: Int64] = [:]
    ) {
        guard isEnabled || acceptsBeforeConfiguration() else { return }
        aggregator.record(operation, seconds: seconds, outcome: outcome, items: items, budgetMs: budgetMs, includeDuration: includeDuration, work: work)
    }

    static func screenVisible(_ screen: String) {
        guard isEnabled, PerformanceOperationName.isValid(screen) else { return }
        lock.withLock { currentScreen = screen }
    }

    static func refreshStarted() { guard isEnabled else { return }; lock.withLock { refreshDepth += 1 } }
    static func refreshFinished() { lock.withLock { refreshDepth = max(0, refreshDepth - 1) } }
    static func playbackChanged(_ active: Bool) { guard isEnabled else { return }; lock.withLock { playbackActive = active } }

    static func addContext(_ name: String, seconds: Double) {
        guard isEnabled else { return }
        aggregator.addContext(name, seconds: seconds)
    }

    private static func acceptsBeforeConfiguration() -> Bool {
        lock.withLock {
            guard !configurationKnown, pendingStartup < pendingStartupLimit else { return false }
            pendingStartup += 1
            return true
        }
    }

    /// Called once the saved choice has been read, and whenever the person changes it. Off
    /// discards everything held; MetricKit diagnostics subscribe only while on.
    static func enabledDidChange(_ enabled: Bool) {
        lock.withLock { configurationKnown = true }
        if !enabled {
            aggregator.reset()
            lock.withLock { currentScreen = nil; refreshDepth = 0; playbackActive = false }
        }
        RemoteMetricKit.shared.setActive(enabled)
    }

    /// Closes the current timing window and queues it for upload if it holds anything.
    static func closeWindow(environment: PerformanceEnvironment) {
        guard isEnabled else { return }
        var environment = environment
        lock.withLock {
            environment.activeScreen = currentScreen
            environment.activeActivities = (refreshDepth > 0 ? ["feedRefresh"] : []) + (playbackActive ? ["playback"] : [])
        }
        guard let report = aggregator.drain(environment: environment) else { return }
        let failed = report.operations.contains { ($0.outcomes[PerformanceOutcome.failure.rawValue] ?? 0) > 0 }
        send(.perf, PerformanceAggregator.summary(of: report), level: failed ? .warn : .info,
             category: "Performance", detail: report)
    }

    /// Encodes `detail` and sends it. `message` is the line shown by the log viewer.
    static func send<T: Encodable>(
        _ kind: RemoteRecordKind,
        _ message: String,
        level: RemoteLogLevel = .info,
        category: String,
        detail: T
    ) {
        guard isEnabled, let data = try? encode(detail) else { return }
        RemoteLogUploader.phone.record(kind: kind, message: message, level: level, category: category, detail: data)
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
