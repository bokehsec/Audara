//
//  StorytellerPositionMapper.swift
//  Audara
//
//  ST-03: pure conversion between Audara's continuous local timeline (seconds) and
//  Storyteller locators. No networking, no Core Data.
//
//  Three locator families exist on the server (docs/validation/2026-09-24-storyteller-api-contract.md):
//  - audio locators written by Storyteller's mobile app: href = original file (as listed in
//    the audiobook package's readingOrder), `t=<seconds>` fragment;
//  - audio locators written by the web player: href may be a server-generated per-chapter
//    track (`00001-00001.mp3`) for single files with chapters;
//  - text locators written by the readaloud reader: href = XHTML chapter, fragment = sentence ID.
//  Audara reads all three and writes the audio form, or the text form for readaloud books.
//

import Foundation

/// Everything needed to map positions for one imported book. Stored on the link as JSON.
struct StorytellerTrackMap: Codable, Equatable {
    static let currentVersion = 1

    struct Track: Codable, Equatable {
        /// Exactly as the server's package manifest lists it (the mobile app writes this).
        let href: String
        let type: String
        let serverDuration: Double
        /// Start of this track on Audara's local timeline.
        let localStart: Double
    }

    /// A server-generated track in the web player's manifest (e.g. per-chapter splits),
    /// positioned on the server timeline.
    struct AlternateTrack: Codable, Equatable {
        let href: String
        let serverStart: Double
        let duration: Double
    }

    struct Chapter: Codable, Equatable {
        let title: String
        /// Start on the server timeline.
        let serverStart: Double
    }

    var version: Int = StorytellerTrackMap.currentVersion
    /// The server audiobook asset fingerprint the map was built from.
    let fingerprint: String
    let tracks: [Track]
    var alternateTracks: [AlternateTrack] = []
    var chapters: [Chapter] = []
    var readaloud: StorytellerReadaloudIndex?

    var serverTotalDuration: Double { tracks.reduce(0) { $0 + $1.serverDuration } }

    /// Server-timeline start of each track.
    var serverStarts: [Double] {
        var starts: [Double] = []
        var acc = 0.0
        for track in tracks { starts.append(acc); acc += track.serverDuration }
        return starts
    }
}

/// Sentence clips from a readaloud EPUB's media overlays, placed on the server timeline.
struct StorytellerReadaloudIndex: Codable, Equatable {
    struct Clip: Codable, Equatable {
        /// XHTML path relative to the publication root (the form locators use).
        let href: String
        let fragment: String
        let serverBegin: Double
        let serverEnd: Double
    }

    /// Readaloud asset fingerprint; a change means the book was re-aligned.
    let fingerprint: String
    /// Clips in reading order.
    let clips: [Clip]
}

enum StorytellerPositionResolution: Equatable {
    /// Mapped from an exact time or sentence.
    case exact(Double)
    /// Mapped from a proportion only (e.g. text locator without a sentence). Usable as an
    /// offer to the user, never written back as if exact.
    case approximate(Double)
    case unmappable(Reason)

    enum Reason: String, Equatable {
        case unknownHref
        case invalidValue
        case emptyMap
    }

    var seconds: Double? {
        switch self {
        case .exact(let s), .approximate(let s): return s
        case .unmappable: return nil
        }
    }
}

struct StorytellerPositionMapper {
    let map: StorytellerTrackMap

    /// Tolerance for boundary rounding between server and local durations.
    static let boundaryEpsilon = 0.001

    // MARK: - Incoming (server → local)

    func localSeconds(for locator: StorytellerLocator) -> StorytellerPositionResolution {
        guard !map.tracks.isEmpty else { return .unmappable(.emptyMap) }

        if locator.type.hasPrefix("audio/") || locator.timeFragmentSeconds != nil {
            if let resolved = resolveAudio(locator) { return resolved }
        }
        if let readaloud = map.readaloud, let resolved = resolveText(locator, index: readaloud) {
            return resolved
        }
        if let total = locator.locations?.totalProgression {
            guard total.isFinite, total >= 0, total <= 1.0001 else { return .unmappable(.invalidValue) }
            return .approximate(localFromServer(min(total, 1) * map.serverTotalDuration))
        }
        return .unmappable(.unknownHref)
    }

    private func resolveAudio(_ locator: StorytellerLocator) -> StorytellerPositionResolution? {
        let href = Self.normalizedHref(locator.href)
        if let index = map.tracks.firstIndex(where: { Self.normalizedHref($0.href) == href }) {
            let track = map.tracks[index]
            guard let offset = audioOffset(locator, duration: track.serverDuration) else {
                return .unmappable(.invalidValue)
            }
            let clamped = min(max(offset, 0), track.serverDuration)
            return .exact(track.localStart + clamped)
        }
        if let alt = map.alternateTracks.first(where: { Self.normalizedHref($0.href) == href }) {
            guard let offset = audioOffset(locator, duration: alt.duration) else { return .unmappable(.invalidValue) }
            let clamped = min(max(offset, 0), alt.duration)
            return .exact(localFromServer(alt.serverStart + clamped))
        }
        return nil
    }

    private func audioOffset(_ locator: StorytellerLocator, duration: Double) -> Double? {
        if let t = locator.timeFragmentSeconds {
            return t.isFinite ? t : nil
        }
        if let p = locator.locations?.progression {
            return p.isFinite ? p * duration : nil
        }
        return nil
    }

    private func resolveText(_ locator: StorytellerLocator, index: StorytellerReadaloudIndex) -> StorytellerPositionResolution? {
        let href = Self.normalizedHref(locator.href)
        let chapterClips = index.clips.filter { Self.normalizedHref($0.href) == href }
        guard !chapterClips.isEmpty else { return nil }

        if let fragment = locator.locations?.fragments?.first(where: { !$0.isEmpty }),
           let clip = chapterClips.first(where: { $0.fragment == fragment }) {
            return .exact(localFromServer(clip.serverBegin))
        }
        if let progression = locator.locations?.progression, progression.isFinite {
            let p = min(max(progression, 0), 1)
            let clip = chapterClips[min(Int((Double(chapterClips.count) * p).rounded(.down)), chapterClips.count - 1)]
            return .approximate(localFromServer(clip.serverBegin))
        }
        return .approximate(localFromServer(chapterClips[0].serverBegin))
    }

    // MARK: - Outgoing (local → server)

    /// The locator to write for a local position. Readaloud books get a text locator on the
    /// sentence playing at that moment; others get an audio locator on the original track.
    func locator(forLocalSeconds seconds: Double, completion: Bool = false) -> StorytellerLocator? {
        guard !map.tracks.isEmpty, seconds.isFinite else { return nil }
        let total = map.serverTotalDuration
        guard total > 0 else { return nil }

        let serverSeconds = completion ? total : serverFromLocal(seconds)
        if let readaloud = map.readaloud, !readaloud.clips.isEmpty {
            return textLocator(serverSeconds: serverSeconds, index: readaloud, completion: completion)
        }
        return audioLocator(serverSeconds: serverSeconds, completion: completion)
    }

    private func audioLocator(serverSeconds: Double, completion: Bool) -> StorytellerLocator {
        let starts = map.serverStarts
        let total = map.serverTotalDuration
        var index = map.tracks.count - 1
        for i in 0..<map.tracks.count where serverSeconds < starts[i] + map.tracks[i].serverDuration - Self.boundaryEpsilon {
            index = i
            break
        }
        let track = map.tracks[index]
        let offset = min(max(serverSeconds - starts[index], 0), track.serverDuration)
        let progression = track.serverDuration > 0 ? offset / track.serverDuration : 0
        return StorytellerLocator(
            href: track.href,
            type: track.type,
            title: nil,
            locations: .init(
                fragments: ["t=\(Self.format(offset))"],
                progression: progression,
                totalProgression: completion ? 1.0 : min(max(serverSeconds / total, 0), 1)
            )
        )
    }

    private func textLocator(serverSeconds: Double, index: StorytellerReadaloudIndex, completion: Bool) -> StorytellerLocator {
        let clips = index.clips
        // The clip playing at this moment, or the last one that started before it (gaps).
        var chosen = 0
        if completion {
            chosen = clips.count - 1
        } else {
            for (i, clip) in clips.enumerated() where clip.serverBegin <= serverSeconds + Self.boundaryEpsilon {
                if i == 0 || clip.serverBegin >= clips[chosen].serverBegin { chosen = i }
            }
        }
        let clip = clips[chosen]
        let sameChapter = clips.filter { $0.href == clip.href }
        let position = sameChapter.firstIndex(of: clip) ?? 0
        let total = map.serverTotalDuration
        return StorytellerLocator(
            href: clip.href,
            type: "application/xhtml+xml",
            title: nil,
            locations: .init(
                fragments: [clip.fragment],
                progression: sameChapter.isEmpty ? 0 : Double(position) / Double(sameChapter.count),
                totalProgression: completion ? 1.0 : min(max(serverSeconds / max(total, 1), 0), 1)
            )
        )
    }

    // MARK: - Timeline conversion

    func serverFromLocal(_ local: Double) -> Double {
        let starts = map.serverStarts
        var index = 0
        for (i, track) in map.tracks.enumerated() where local >= track.localStart - Self.boundaryEpsilon {
            index = i
        }
        let track = map.tracks[index]
        let offset = min(max(local - track.localStart, 0), track.serverDuration)
        return starts[index] + offset
    }

    func localFromServer(_ server: Double) -> Double {
        let starts = map.serverStarts
        var index = 0
        for i in 0..<map.tracks.count where server >= starts[i] - Self.boundaryEpsilon {
            index = i
        }
        let track = map.tracks[index]
        let offset = min(max(server - starts[index], 0), track.serverDuration)
        return track.localStart + offset
    }

    // MARK: - Helpers

    /// Locator hrefs appear both percent-encoded and plain, sometimes with a leading slash.
    static func normalizedHref(_ href: String) -> String {
        var value = href.removingPercentEncoding ?? href
        if let hash = value.firstIndex(of: "#") { value = String(value[..<hash]) }
        while value.hasPrefix("/") { value.removeFirst() }
        return value
    }

    static func format(_ seconds: Double) -> String {
        let rounded = (seconds * 1000).rounded() / 1000
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }
}

// MARK: - Building maps

enum StorytellerTrackMapBuilder {
    enum BuildError: Error, Equatable {
        case noTracks
        case trackCountMismatch(expected: Int, actual: Int)
    }

    /// Builds the map from the audiobook package manifest and the local durations measured
    /// at import (same order). Local starts come from Audara's own timeline.
    static func build(
        fingerprint: String,
        packageTracks: [(href: String, type: String, duration: Double)],
        localDurations: [Double],
        packageChapters: [(title: String, href: String, offset: Double)],
        listenManifest: StorytellerListenManifest?
    ) throws -> StorytellerTrackMap {
        guard !packageTracks.isEmpty else { throw BuildError.noTracks }
        guard packageTracks.count == localDurations.count else {
            throw BuildError.trackCountMismatch(expected: packageTracks.count, actual: localDurations.count)
        }
        var localStart = 0.0
        var tracks: [StorytellerTrackMap.Track] = []
        for (index, track) in packageTracks.enumerated() {
            let serverDuration = track.duration > 0 ? track.duration : localDurations[index]
            tracks.append(.init(href: track.href, type: track.type, serverDuration: serverDuration, localStart: localStart))
            localStart += localDurations[index]
        }
        var map = StorytellerTrackMap(fingerprint: fingerprint, tracks: tracks)
        let starts = map.serverStarts

        map.chapters = packageChapters.compactMap { chapter in
            guard let index = tracks.firstIndex(where: {
                StorytellerPositionMapper.normalizedHref($0.href) == StorytellerPositionMapper.normalizedHref(chapter.href)
            }) else { return nil }
            return .init(title: chapter.title, serverStart: starts[index] + max(0, chapter.offset))
        }
        .sorted { $0.serverStart < $1.serverStart }

        if let listenManifest {
            let known = Set(tracks.map { StorytellerPositionMapper.normalizedHref($0.href) })
            var acc = 0.0
            var alternates: [StorytellerTrackMap.AlternateTrack] = []
            var listenStarts: [String: Double] = [:]
            for link in listenManifest.readingOrder {
                let duration = link.duration ?? 0
                listenStarts[StorytellerPositionMapper.normalizedHref(link.href)] = acc
                if !known.contains(StorytellerPositionMapper.normalizedHref(link.href)) {
                    alternates.append(.init(href: link.href, serverStart: acc, duration: duration))
                }
                acc += duration
            }
            map.alternateTracks = alternates
            if map.chapters.isEmpty {
                map.chapters = (listenManifest.toc ?? []).compactMap { link in
                    let parts = link.href.split(separator: "#", maxSplits: 1).map(String.init)
                    guard let start = listenStarts[StorytellerPositionMapper.normalizedHref(parts[0])] else { return nil }
                    let offset = parts.count == 2 && parts[1].hasPrefix("t=") ? (Double(parts[1].dropFirst(2)) ?? 0) : 0
                    return .init(title: link.title ?? "", serverStart: start + max(0, offset))
                }.sorted { $0.serverStart < $1.serverStart }
            }
        }
        return map
    }

    /// Chapter starts on the server timeline, one list per original track. A track without
    /// chapters counts as a single chapter starting at its beginning.
    static func chapterAnchors(for map: StorytellerTrackMap) -> [[Double]] {
        let starts = map.serverStarts
        return map.tracks.indices.map { index in
            let begin = starts[index]
            let end = begin + map.tracks[index].serverDuration
            let inside = map.chapters.map(\.serverStart).filter { $0 >= begin - 0.5 && $0 < end - 0.5 }.sorted()
            if inside.isEmpty || inside.first! > begin + 0.5 { return [begin] + inside }
            return inside
        }
    }
}
