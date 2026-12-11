import Foundation
import os

// Logger instances for performance logging
// These match the categories defined in Services/Log.swift
private let perfInteractionLog = Logger(subsystem: "com.audara.app", category: "interaction")
private let perfUITimingLog = Logger(subsystem: "com.audara.app", category: "ui_timing")
private let perfSignpostLog = OSLog(subsystem: "com.audara.app", category: "ux_performance")

/// Tracks a single user interaction through multiple stages
struct InteractionTrace {
    let id: UUID
    let interactionType: InteractionType
    let startTime: CFAbsoluteTime
    var stages: [Stage] = []
    var metadata: [String: String] = [:]

    struct Stage {
        let name: String
        let timestamp: CFAbsoluteTime
        let thread: String
        var duration: CFAbsoluteTime? // Time since previous stage
    }

    enum InteractionType: String {
        // iOS Interactions
        case playButton = "play_button"
        case pauseButton = "pause_button"
        case skipForward = "skip_forward"
        case skipBackward = "skip_backward"
        case seek = "seek"
        case rateChange = "rate_change"
        case volumeChange = "volume_change"
        case sleepTimer = "sleep_timer"
        case tabSwitch = "tab_switch"
        case episodeSelect = "episode_select"
        case podcastStartup = "podcast_startup"
        case downloadTap = "download_tap"
        case miniPlayerTap = "mini_player_tap"
        case addBookmark = "add_bookmark"
        case jumpToBookmark = "jump_to_bookmark"

        // Watch Interactions
        case watchPlayPause = "watch_play_pause"
        case watchSkip = "watch_skip"
        case watchRateChange = "watch_rate_change"
        case watchQuickAction = "watch_quick_action"
    }
}

/// Performance budgets for different interaction types (in milliseconds)
enum PerformanceBudget {
    static let playPause: Double = 50 // Should feel instant
    static let skip: Double = 50
    static let seek: Double = 100 // Allow for seeking animation
    static let tabSwitch: Double = 100
    static let episodeLoad: Double = 200
    static let download: Double = 500 // Async, but UI should respond quickly

    static func budget(for type: InteractionTrace.InteractionType) -> Double {
        switch type {
        case .playButton, .pauseButton, .watchPlayPause:
            return playPause
        case .skipForward, .skipBackward, .watchSkip:
            return skip
        case .seek:
            return seek
        case .tabSwitch:
            return tabSwitch
        case .episodeSelect:
            return episodeLoad
        case .downloadTap:
            return download
        default:
            return 100
        }
    }

    static func exceedsBudget(_ duration: Double, for type: InteractionTrace.InteractionType) -> Bool {
        return duration * 1000 > budget(for: type)
    }
}

/// Lightweight performance logger with minimal overhead
/// Thread-safe: Can be called from any thread
///
/// Debug builds: always on, results go to os.Logger and signposts (Instruments).
/// TestFlight builds (`FeatureFlags.diagnosticsEnabled`): on only while Remote Logging is on;
/// interaction totals and signpost-interval durations are aggregated per operation and sent
/// through `RemoteTelemetry`. Off, every call returns after one check.
class PerformanceLogger {
    static let shared = PerformanceLogger()

    private let queue = DispatchQueue(label: "com.audara.performanceLogger", attributes: .concurrent)

    private var activeTraces: [UUID: InteractionTrace] = [:]
    private var activePodcastStartupJourney: PodcastStartupJourney?
    private let maxActiveTraces = 20 // Prevent memory bloat

    private static var isEnabled: Bool { UITimings.isActive }

    /// The podcast startup journey defers low-priority startup work while it is open
    /// (`waitForPodcastStartupJourneyToFinish`), so it stays Debug-only: enabling telemetry in
    /// TestFlight must not change what the app does. `item.*` timings cover the same path there.
    #if DEBUG
    private static let isJourneyEnabled = true
    #else
    private static let isJourneyEnabled = false
    #endif

    private init() {}

    private struct PodcastStartupJourney {
        let interactionId: UUID
        let playableId: UUID
        var pauseRequested = false
    }

    struct SignpostInterval {
        let name: StaticString
        let id: OSSignpostID
        let startedAt: CFAbsoluteTime
        let metadata: String
    }

    @inline(__always)
    private static func currentThreadLabel() -> String {
        Thread.isMainThread ? "main" : "bg"
    }

    /// Start tracking a new interaction (Stage 0)
    @inline(__always)
    func startInteraction(_ type: InteractionTrace.InteractionType, metadata: [String: String] = [:]) -> UUID? {
        guard Self.isEnabled else { return nil }

        let id = UUID()
        let trace = InteractionTrace(
            id: id,
            interactionType: type,
            startTime: PerformanceClock.now(),
            metadata: metadata
        )

        queue.async(flags: .barrier) { [weak self] in
            self?.activeTraces[id] = trace
            self?.enforceMemoryLimits()
        }

        perfInteractionLog.debug("[\(id.uuidString.prefix(8), privacy: .public)] START \(type.rawValue, privacy: .public)")
        return id
    }

    @inline(__always)
    func beginInterval(_ name: StaticString, metadata: String = "") -> SignpostInterval? {
        guard Self.isEnabled else { return nil }

        let id = OSSignpostID(log: perfSignpostLog)
        os_signpost(.begin, log: perfSignpostLog, name: name, signpostID: id, "%{public}s", metadata)
        return SignpostInterval(
            name: name,
            id: id,
            startedAt: PerformanceClock.now(),
            metadata: metadata
        )
    }

    @inline(__always)
    func endInterval(_ interval: SignpostInterval?, result: String = "", outcome: PerformanceOutcome = .success, items: Int? = nil, budgetMs: Double? = nil) {
        guard Self.isEnabled, let interval else { return }

        let durationMs = (PerformanceClock.now() - interval.startedAt) * 1000
        let message: String
        if result.isEmpty {
            message = interval.metadata
        } else if interval.metadata.isEmpty {
            message = result
        } else {
            message = "\(interval.metadata) | \(result)"
        }

        os_signpost(.end, log: perfSignpostLog, name: interval.name, signpostID: interval.id, "%{public}s", message)
        // The name is a code identifier (StaticString); metadata and result are never sent.
        let crossed = PerformanceClock.crossedBackground(since: interval.startedAt)
        RemoteTelemetry.record(String(describing: interval.name), seconds: durationMs / 1000,
                               outcome: crossed ? .incomplete : outcome, items: items, budgetMs: budgetMs,
                               includeDuration: !crossed,
                               work: [Thread.isMainThread ? "mainCalls" : "backgroundCalls": 1,
                                      "backgroundCrossings": crossed ? 1 : 0])
        guard durationMs >= 1 else { return }
        perfUITimingLog.debug("SIGNPOST \(String(describing: interval.name), privacy: .public): \(String(format: "%.2f", durationMs), privacy: .public)ms \(message, privacy: .public)")
    }

    /// Record a stage in the interaction lifecycle
    @inline(__always)
    func recordStage(
        _ id: UUID?,
        stageName: String,
        threadName: String = PerformanceLogger.currentThreadLabel()
    ) {
        guard Self.isEnabled, let id = id else { return }

        let now = PerformanceClock.now()
        let backgroundAtCall = PerformanceClock.latestBackgroundTime
        queue.async(flags: .barrier) { [weak self] in
            guard let self = self, var trace = self.activeTraces[id] else { return }
            let previousTime = trace.stages.last?.timestamp ?? trace.startTime
            let duration = now - previousTime

            let stage = InteractionTrace.Stage(
                name: stageName,
                timestamp: now,
                thread: threadName,
                duration: duration
            )

            if stageName == "published_is_playing_updated" || stageName == "seek_prepared" {
                let crossed = backgroundAtCall >= trace.startTime && backgroundAtCall <= now
                RemoteTelemetry.record("ack." + trace.interactionType.rawValue, seconds: now - trace.startTime,
                                       outcome: crossed ? .incomplete : .success, budgetMs: 50,
                                       includeDuration: !crossed,
                                       work: crossed ? ["backgroundCrossings": 1] : [:])
            }
            trace.stages.append(stage)
            self.activeTraces[id] = trace

            // Log only if duration exceeds threshold (filter noise)
            if duration > 0.001 { // 1ms threshold
                let durationMs = duration * 1000
                perfUITimingLog.debug("[\(id.uuidString.prefix(8), privacy: .public)] \(stageName, privacy: .public): \(String(format: "%.2f", durationMs), privacy: .public)ms [\(threadName, privacy: .public)]")
            }
        }
    }

    /// Complete tracking and log summary
    @inline(__always)
    func endInteraction(_ id: UUID?, outcome: PerformanceOutcome? = nil) {
        guard Self.isEnabled, let id = id else { return }

        let endedAt = PerformanceClock.now()
        let backgroundAtCall = PerformanceClock.latestBackgroundTime
        queue.async(flags: .barrier) { [weak self] in
            guard let self = self, let trace = self.activeTraces[id] else { return }

            let totalDuration = endedAt - trace.startTime
            self.activeTraces.removeValue(forKey: id)
            RemoteTelemetry.record(
                PerformanceOperationName.interaction(trace.interactionType.rawValue),
                seconds: totalDuration,
                outcome: outcome ?? ((backgroundAtCall >= trace.startTime && backgroundAtCall <= endedAt) ? .incomplete : .success),
                budgetMs: trace.interactionType == .podcastStartup ? nil : PerformanceBudget.budget(for: trace.interactionType),
                includeDuration: !(backgroundAtCall >= trace.startTime && backgroundAtCall <= endedAt),
                work: (backgroundAtCall >= trace.startTime && backgroundAtCall <= endedAt) ? ["backgroundCrossings": 1] : [:]
            )

            // Log summary if total time exceeds threshold
            if totalDuration > 0.016 { // 16ms (one frame at 60fps)
                let summary = self.buildSummary(trace, totalDuration: totalDuration)
                perfInteractionLog.info("\(summary, privacy: .public)")
            }
        }
    }

    private func buildSummary(_ trace: InteractionTrace, totalDuration: CFAbsoluteTime) -> String {
        let totalMs = totalDuration * 1000
        let stages = trace.stages.map { stage in
            let durationMs = (stage.duration ?? 0) * 1000
            return "\(stage.name)=\(String(format: "%.1f", durationMs))ms[\(stage.thread)]"
        }.joined(separator: ", ")

        let metadata = trace.metadata.isEmpty ? "" : " | \(trace.metadata)"

        let budgetStatus: String
        if trace.interactionType == .podcastStartup {
            budgetStatus = ""
        } else {
            let budget = PerformanceBudget.budget(for: trace.interactionType)
            budgetStatus = totalMs > budget ? " ⚠️ EXCEEDS BUDGET (\(Int(budget))ms)" : ""
        }

        return "[\(trace.id.uuidString.prefix(8))] \(trace.interactionType.rawValue): TOTAL=\(String(format: "%.1f", totalMs))ms\(budgetStatus) | \(stages)\(metadata)"
    }

    private func enforceMemoryLimits() {
        if activeTraces.count > maxActiveTraces {
            // Remove oldest traces
            let sorted = activeTraces.sorted { $0.value.startTime < $1.value.startTime }
            for (key, _) in sorted.prefix(5) {
                activeTraces.removeValue(forKey: key)
            }
        }
    }

    private func currentPodcastStartupJourney() -> PodcastStartupJourney? {
        queue.sync {
            activePodcastStartupJourney
        }
    }

    func isPodcastStartupJourneyActive() -> Bool {
        currentPodcastStartupJourney() != nil
    }

    func waitForPodcastStartupJourneyToFinish(
        maxWait: Duration = .seconds(15),
        pollInterval: Duration = .milliseconds(250)
    ) async {
        guard Self.isJourneyEnabled else { return }

        let deadline = ContinuousClock.now + maxWait
        while isPodcastStartupJourneyActive() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: pollInterval)
        }
    }

    func beginPodcastStartupJourney(for playable: any Playable, source: String = "podcast_tap") {
        guard Self.isJourneyEnabled, Self.isEnabled, playable.playableType == .podcastEpisode else { return }

        if let previous = currentPodcastStartupJourney() {
            recordStage(previous.interactionId, stageName: "journey_superseded")
            endInteraction(previous.interactionId)
        }

        let interactionId = startInteraction(
            .podcastStartup,
            metadata: [
                "playableId": playable.playableId.uuidString,
                "playableType": playable.playableType.rawValue,
                "source": source,
                "title": playable.playableTitle
            ]
        )

        queue.async(flags: .barrier) { [weak self] in
            guard let self else { return }
            if let interactionId {
                self.activePodcastStartupJourney = PodcastStartupJourney(
                    interactionId: interactionId,
                    playableId: playable.playableId
                )
            } else {
                self.activePodcastStartupJourney = nil
            }
        }
    }

    func recordPodcastStartupStage(_ stageName: String, playableId: UUID? = nil) {
        guard let journey = currentPodcastStartupJourney() else { return }
        if let playableId, journey.playableId != playableId {
            return
        }
        recordStage(journey.interactionId, stageName: stageName)
    }

    func markPodcastStartupPauseRequested(for playableId: UUID?) {
        guard let playableId else { return }
        guard let journey = currentPodcastStartupJourney(), journey.playableId == playableId else { return }

        recordStage(journey.interactionId, stageName: "pause_button_tap")
        queue.async(flags: .barrier) { [weak self] in
            guard let self else { return }
            guard self.activePodcastStartupJourney?.playableId == playableId else { return }
            self.activePodcastStartupJourney?.pauseRequested = true
        }
    }

    func endPodcastStartupJourneyIfPauseWasRequested(for playableId: UUID?, finalStage: String = "pause_completed") {
        guard let playableId else { return }
        guard let journey = currentPodcastStartupJourney(),
              journey.playableId == playableId,
              journey.pauseRequested else {
            return
        }

        recordStage(journey.interactionId, stageName: finalStage)
        endInteraction(journey.interactionId)

        queue.async(flags: .barrier) { [weak self] in
            guard let self else { return }
            guard self.activePodcastStartupJourney?.playableId == playableId else { return }
            self.activePodcastStartupJourney = nil
        }
    }

    func endPodcastStartupJourney(for playableId: UUID?, finalStage: String) {
        guard let playableId else { return }
        guard let journey = currentPodcastStartupJourney(), journey.playableId == playableId else { return }

        recordStage(journey.interactionId, stageName: finalStage)
        endInteraction(journey.interactionId)

        queue.async(flags: .barrier) { [weak self] in
            guard let self else { return }
            guard self.activePodcastStartupJourney?.playableId == playableId else { return }
            self.activePodcastStartupJourney = nil
        }
    }
}

// MARK: - Convenience Extensions

extension PerformanceLogger {
    @MainActor
    func startPlaybackSelectionInteraction(for playable: any Playable) -> UUID? {
        if playable.playableType == .podcastEpisode {
            beginPodcastStartupJourney(for: playable)
            recordPodcastStartupStage("tap_received", playableId: playable.playableId)
        }

        let interactionId = startInteraction(
            .episodeSelect,
            metadata: ["playableType": playable.playableType.rawValue]
        )
        recordStage(interactionId, stageName: "tap_received")
        return interactionId
    }
}
