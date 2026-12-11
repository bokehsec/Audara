import Foundation

/// A display/seek window on the absolute book timeline. Persistence and sync never use local time.
struct PlaybackSection: Equatable, Sendable {
    enum Kind: String, Sendable { case chapter = "Chapter", segment = "Segment", item = "Playback" }
    let start: TimeInterval
    let end: TimeInterval
    let title: String
    let kind: Kind

    var duration: TimeInterval { max(0, end - start) }
    func elapsed(at time: TimeInterval) -> TimeInterval {
        guard time.isFinite else { return 0 }
        return min(max(time - start, 0), duration)
    }
    func progress(at time: TimeInterval) -> Double {
        duration > 0 ? elapsed(at: time) / duration : 0
    }
    func absoluteTime(forProgress progress: Double) -> TimeInterval {
        start + min(max(progress.isFinite ? progress : 0, 0), 1) * duration
    }
    func absoluteTime(forElapsed elapsed: TimeInterval) -> TimeInterval {
        start + min(max(elapsed.isFinite ? elapsed : 0, 0), duration)
    }
}

/// Pure timeline construction, shared by playback, UI and system transport controls.
enum PlaybackSectionTimeline {
    struct Marker: Sendable {
        let time: TimeInterval
        let title: String?
    }
    struct Part: Sendable {
        let start: TimeInterval
        let duration: TimeInterval
        let markers: [Marker]
    }

    static func build(duration: TimeInterval, parts: [Part]) -> [PlaybackSection] {
        guard duration.isFinite, duration > 0 else { return [] }
        var sections: [PlaybackSection] = []
        func addSegments(from start: Double, to end: Double) {
            var cursor = start
            while cursor < end {
                let next = min(cursor + 1800, end)
                sections.append(PlaybackSection(start: cursor, end: next, title: "", kind: .segment))
                cursor = next
            }
        }
        var cursor = 0.0
        for part in parts.sorted(by: { $0.start < $1.start }) {
            guard part.start.isFinite, part.duration.isFinite, part.duration > 0 else { continue }
            let start = max(cursor, max(0, part.start))
            let end = min(duration, part.start + part.duration)
            guard end > start else { continue }
            if start > cursor { addSegments(from: cursor, to: start) }
            var markers: [Marker] = []
            for marker in part.markers.filter({ $0.time.isFinite && $0.time >= 0 && $0.time < part.duration })
                .sorted(by: { $0.time < $1.time }) {
                let absolute = part.start + marker.time
                guard absolute >= start, absolute < end else { continue }
                // Duplicate/near-duplicate starts cannot form useful scrub ranges.
                if let previous = markers.last, absolute - previous.time < 0.1 { continue }
                markers.append(Marker(time: absolute, title: marker.title))
            }
            if markers.isEmpty {
                addSegments(from: start, to: end)
            } else {
                if let first = markers.first, first.time > start { addSegments(from: start, to: first.time) }
                for (index, marker) in markers.enumerated() {
                    let next = index + 1 < markers.count ? markers[index + 1].time : end
                    let title = marker.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    sections.append(PlaybackSection(start: marker.time, end: next, title: title, kind: .chapter))
                }
            }
            cursor = end
        }
        if cursor < duration { addSegments(from: cursor, to: duration) }
        return sections.enumerated().map { index, section in
            PlaybackSection(start: section.start, end: section.end,
                            title: section.title.isEmpty ? "\(section.kind.rawValue) \(index + 1)" : section.title,
                            kind: section.kind)
        }
    }

    static func index(at time: TimeInterval, in sections: [PlaybackSection]) -> Int? {
        guard !sections.isEmpty else { return nil }
        let time = time.isFinite ? time : 0
        return sections.lastIndex(where: { time >= $0.start }) ?? 0
    }
}

/// Snapshot of the timeline actually published to a system scrubber.
struct SystemPlaybackTimeline: Equatable, Sendable {
    let playableID: UUID
    let section: PlaybackSection
}

/// Whole-book remaining-time text shared by Home and the audiobook library.
enum AudiobookTimeRemainingFormatter {
    static func string(duration: TimeInterval, currentTime: TimeInterval) -> String {
        guard duration.isFinite, duration > 0, currentTime.isFinite else {
            return "Duration unavailable"
        }
        let remaining = max(0, duration - max(0, currentTime))
        guard remaining < Double(Int.max) else { return "Duration unavailable" }
        let totalSeconds = Int(remaining)
        let hours = totalSeconds / 3600
        let minutes = totalSeconds / 60 % 60
        let seconds = totalSeconds % 60
        let secondsText = String(format: "%02d", seconds)
        if hours > 0 {
            return "\(hours):\(String(format: "%02d", minutes)):\(secondsText) left"
        }
        return "\(minutes):\(secondsText) left"
    }
}
