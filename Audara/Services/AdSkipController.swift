//
//  AdSkipController.swift
//  Audara
//
//  Pure logic for skipping marked ad ranges during podcast playback (PP-2). No AVFoundation,
//  no Core Data: `AudioManager` (iPhone) and `WatchAudioManager` (Watch) feed it playback ticks and
//  seeks and carry out what it says. Compiled into both app targets, so it must not reference
//  PinePods types (see `AdSegmentNormalizer+PinePods.swift`).
//

import Foundation

/// A stretch of an episode (seconds) that is an ad.
struct AdRange: Equatable, Hashable, Codable, Sendable {
    var start: Double
    var end: Double

    var length: Double { end - start }
}

/// What the player shows after an automatic skip, so the listener can undo it.
struct AdSkipEvent: Equatable, Identifiable {
    let id = UUID()
    let range: AdRange
    /// Where playback was when the skip happened.
    let skippedFrom: Double
    let skippedTo: Double
}

// MARK: - Marks → ranges

enum AdSegmentNormalizer {
    /// Ranges shorter than this are not worth a skip (and are usually noise).
    static let minimumLength: Double = 3

    static func normalize(_ ranges: [AdRange]) -> [AdRange] {
        var merged: [AdRange] = []
        for range in ranges.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            if var last = merged.last, range.start <= last.end {
                last.end = max(last.end, range.end)
                merged[merged.count - 1] = last
            } else {
                merged.append(range)
            }
        }
        return merged.filter { $0.length >= minimumLength }
    }
}

// MARK: - Fit rule

/// Whether marks made for one copy of an episode may be applied to the file being played.
enum AdMarksFitRule {
    static func tolerance(for analyzedDuration: Double) -> Double {
        max(2, analyzedDuration * 0.003)
    }

    /// Usable when the local file is the copy the server analysed (confirmed by the server), or
    /// when the playing asset's length matches the analysed length closely enough.
    static func isUsable(
        localFileIsServerCopy: Bool,
        downloadState: String?,
        analyzedDuration: Double,
        assetDuration: Double?
    ) -> Bool {
        if localFileIsServerCopy, downloadState == "match" { return true }
        guard analyzedDuration > 0, let assetDuration, assetDuration.isFinite, assetDuration > 0 else { return false }
        return abs(assetDuration - analyzedDuration) <= tolerance(for: analyzedDuration)
    }
}

// MARK: - Controller

/// Decides when playback should jump over an ad, and remembers which ads the listener chose to hear.
///
/// - Playback that *enters* a range (naturally, at the start of the episode, or when resuming
///   inside it) skips to the range's end.
/// - A seek by the listener that lands inside a range marks that range "entered by the listener":
///   it plays until the position leaves it.
struct AdSkipController {
    enum Action: Equatable {
        case skip(range: AdRange, to: Double)
    }

    /// The last second of a range is not worth skipping to.
    static let tailGuard: Double = 1
    /// How close to the end of the episode a range must reach to count as a post-roll.
    static let endGuard: Double = 0.5
    /// After a seek is issued, ticks from before it lands are ignored until the position gets
    /// near the target, or this many ticks have passed.
    static let staleTickLimit = 15
    static let arrivalTolerance: Double = 1.5

    private(set) var ranges: [AdRange] = []
    private(set) var duration: Double = 0
    private var listenerEntered = Set<AdRange>()
    private var awaitedTarget: Double?
    private var staleTicks = 0

    var hasRanges: Bool { !ranges.isEmpty }

    mutating func configure(ranges: [AdRange], duration: Double) {
        let normalized = AdSegmentNormalizer.normalize(ranges)
        self.duration = duration
        guard normalized != self.ranges else { return }
        self.ranges = normalized
        listenerEntered = listenerEntered.filter(normalized.contains)
    }

    mutating func reset() {
        ranges = []
        duration = 0
        listenerEntered = []
        awaitedTarget = nil
        staleTicks = 0
    }

    /// Playback is about to start at `time` (a resume): ticks from before the seek lands are
    /// ignored, but a range that contains `time` is still skipped (the listener did not choose it).
    mutating func expectResume(at time: Double) {
        guard hasRanges, time > 0 else { return }
        awaitedTarget = time
        staleTicks = 0
    }

    /// The listener moved the position (scrub, skip button, remote command, undo).
    mutating func userSeek(to time: Double) {
        guard hasRanges else { return }
        for range in ranges {
            if time >= range.start && time < range.end {
                listenerEntered.insert(range)
            } else {
                listenerEntered.remove(range)
            }
        }
        awaitedTarget = time
        staleTicks = 0
    }

    /// Playback reported a position. Returns the skip to perform, if any.
    mutating func tick(time: Double) -> Action? {
        guard hasRanges, time.isFinite else { return nil }

        if let target = awaitedTarget {
            staleTicks += 1
            if abs(time - target) <= Self.arrivalTolerance || staleTicks > Self.staleTickLimit {
                awaitedTarget = nil
            } else {
                return nil
            }
        }

        // The listener has left any range they were allowed to hear: it is armed again.
        for range in listenerEntered where !(time >= range.start && time < range.end) {
            listenerEntered.remove(range)
        }

        for range in ranges where time >= range.start && time < range.end - Self.tailGuard {
            if listenerEntered.contains(range) { return nil }
            guard let target = skipTarget(for: range) else { return nil }
            awaitedTarget = target
            staleTicks = 0
            return .skip(range: range, to: target)
        }
        return nil
    }

    /// Where to seek to leave `range`, or nil when the range runs to the end of the episode
    /// (a post-roll: let the episode finish normally).
    func skipTarget(for range: AdRange) -> Double? {
        if duration > 0 {
            if range.end >= duration - Self.tailGuard { return nil }
            return min(range.end, duration - Self.endGuard)
        }
        return range.end
    }
}
