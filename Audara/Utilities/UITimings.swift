import Foundation
import SwiftUI
import os

private let uiTimingLog = Logger(subsystem: "com.audara.app", category: "ui_timing")

/// Timings for what people notice as "slow": screens filling in, switching tabs, switching the
/// playing item and artwork appearing. Each result goes to `RemoteTelemetry`,
/// which keeps it only while Remote Logging is on; Debug builds also log it. Measuring costs a
/// clock read and, when on, a lock and a dictionary update.
enum PerformanceClock {
    private static let lock = NSLock()
    private static var lastBackground: TimeInterval = -.infinity
    static var latestBackgroundTime: TimeInterval { lock.withLock { lastBackground } }
    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    static func backgrounded(at time: TimeInterval = now()) { lock.withLock { lastBackground = time } }
    static func crossedBackground(since start: TimeInterval, through end: TimeInterval = now()) -> Bool {
        lock.withLock { lastBackground >= start && lastBackground <= end }
    }
}

enum UITimings {
    /// Target durations (ms). Calls slower than these are counted as over budget.
    enum Budget {
        static let screen: Double = 400
        static let tab: Double = PerformanceBudget.tabSwitch
        static let itemShown: Double = PerformanceBudget.episodeLoad
        static let itemReady: Double = 1500
        static let artworkDecodeMain: Double = 16
        static let artworkDecode: Double = 100
        static let artworkRemote: Double = 1000
    }

    /// Whether timings are taken at all: Debug builds, and TestFlight builds with Remote Logging on.
    static var isActive: Bool {
        #if DEBUG
        return true
        #else
        return FeatureFlags.diagnosticsEnabled && RemoteTelemetry.isEnabled
        #endif
    }

    @inline(__always)
    static func now() -> CFAbsoluteTime { PerformanceClock.now() }

    static func record(
        _ operation: String,
        since start: CFAbsoluteTime,
        outcome: PerformanceOutcome = .success,
        budgetMs: Double? = nil,
        items: Int? = nil
    ) {
        let seconds = PerformanceClock.now() - start
        let crossedBackground = PerformanceClock.crossedBackground(since: start)
        RemoteTelemetry.record(operation, seconds: seconds, outcome: crossedBackground ? .incomplete : outcome,
                               items: items, budgetMs: budgetMs, includeDuration: !crossedBackground,
                               work: crossedBackground ? ["backgroundCrossings": 1] : [:])
        #if DEBUG
        uiTimingLog.debug("TIMING \(operation, privacy: .public) \(String(format: "%.1f", seconds * 1000), privacy: .public)ms \(outcome.rawValue, privacy: .public)")
        #endif
    }

    /// Records at the next main-queue callback. This is a scheduling marker, not a presented frame.
    static func recordAfterFrame(_ operation: String, since start: CFAbsoluteTime, budgetMs: Double?) {
        DispatchQueue.main.async {
            record(operation, since: start, budgetMs: budgetMs)
        }
    }

    // MARK: Tabs

    /// Selection onChange until the next main-queue callback. Call where the selection
    /// changes; `start` should be taken before the state change when available.
    static func tabSelected(_ tab: String, start: CFAbsoluteTime = PerformanceClock.now()) {
        guard isActive else { return }
        RemoteTelemetry.screenVisible("tab." + tab)
        recordAfterFrame(PerformanceOperationName.tab(tab), since: start, budgetMs: Budget.tab)
    }
}

// MARK: - Screen loads

extension View {
    /// Times first appearance until `isReady` and a subsequent main-queue callback
    /// (`screen.<name>`). Measured once per screen instance. Leaving before it is ready records
    /// `cancelled`. Time spent building the screen before it appears is not included; MetricKit
    /// hang reports/profiling are needed for earlier stalls and rendered hitches.
    func screenLoadTiming(_ name: String, isReady: Bool = true) -> some View {
        modifier(ScreenLoadTimingModifier(operation: PerformanceOperationName.screen(name), isReady: isReady))
    }
}

private struct ScreenLoadTimingModifier: ViewModifier {
    let operation: String
    let isReady: Bool
    @State private var startedAt: CFAbsoluteTime?
    @State private var finished = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                RemoteTelemetry.screenVisible(operation)
                guard startedAt == nil, !finished, UITimings.isActive else { return }
                let start = UITimings.now()
                startedAt = start
                if isReady { finish(start) }
            }
            .onChange(of: isReady) { _, ready in
                guard ready, let startedAt, !finished else { return }
                finish(startedAt)
            }
            .onDisappear {
                guard let startedAt, !finished else { return }
                finished = true
                UITimings.record(operation, since: startedAt, outcome: .cancelled)
            }
    }

    private func finish(_ start: CFAbsoluteTime) {
        finished = true
        UITimings.recordAfterFrame(operation, since: start, budgetMs: UITimings.Budget.screen)
    }
}

// MARK: - Switching items

/// Tap on an episode or audiobook until the player shows it (`item.shown.*`) and, for podcast
/// episodes, until AVPlayer reports the item ready to play (`item.ready.podcast`; streams
/// buffer here). Audiobook assets are fully loaded before they are shown, so shown is ready.
/// A newer tap before the previous item is ready records the previous one as `cancelled`.
final class ItemSwitchTiming: @unchecked Sendable {
    static let shared = ItemSwitchTiming()

    private struct Pending {
        let id: UUID
        let isPodcast: Bool
        let start: CFAbsoluteTime
        var shown = false
        var ready = false

        var isComplete: Bool { shown && (ready || !isPodcast) }
    }

    private let lock = NSLock()
    private var pending: Pending?

    func begin(_ playable: any Playable) {
        guard UITimings.isActive else { return }
        let next = Pending(id: playable.playableId, isPodcast: playable.playableType == .podcastEpisode, start: UITimings.now())
        let superseded = lock.withLock { () -> Pending? in
            defer { pending = next }
            return pending
        }
        guard let superseded else { return }
        let outcome: PerformanceOutcome = UITimings.now() - superseded.start > 60 ? .incomplete : .cancelled
        if !superseded.shown {
            UITimings.record(Self.operation(superseded, ready: false), since: superseded.start, outcome: outcome)
        }
        if superseded.isPodcast && !superseded.ready {
            UITimings.record(Self.operation(superseded, ready: true), since: superseded.start, outcome: outcome)
        }
    }

    /// The load finished: the player now shows the item (or failed to load it).
    func shown(_ id: UUID?, success: Bool) {
        guard let match = mark(id, ready: false, success: success) else { return }
        UITimings.record(Self.operation(match, ready: false), since: match.start,
                         outcome: success ? .success : .failure, budgetMs: UITimings.Budget.itemShown)
        if !success && match.isPodcast && !match.ready {
            UITimings.record(Self.operation(match, ready: true), since: match.start, outcome: .failure)
        }
    }

    /// AVPlayer reported the podcast item ready to play (or failed). May arrive before `shown`.
    func ready(_ id: UUID?, success: Bool) {
        guard let match = mark(id, ready: true, success: success), match.isPodcast else { return }
        UITimings.record(Self.operation(match, ready: true), since: match.start,
                         outcome: success ? .success : .failure, budgetMs: UITimings.Budget.itemReady)
    }

    /// Marks one milestone of the pending item; returns it when this call is the first to reach
    /// that milestone. A failed load ends the measurement.
    private func mark(_ id: UUID?, ready: Bool, success: Bool) -> Pending? {
        guard let id else { return nil }
        return lock.withLock { () -> Pending? in
            guard var current = pending, current.id == id else { return nil }
            if ready {
                guard current.isPodcast, !current.ready else { return nil }
                current.ready = true
            } else {
                guard !current.shown else { return nil }
                current.shown = true
            }
            pending = (current.isComplete || !success) ? nil : current
            return current
        }
    }

    private static func operation(_ pending: Pending, ready: Bool) -> String {
        if pending.isPodcast {
            return ready ? PerformanceOperationName.itemReadyPodcast : PerformanceOperationName.itemShownPodcast
        }
        return PerformanceOperationName.itemShownAudiobook
    }
}
