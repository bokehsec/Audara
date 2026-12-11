//
//  WatchAdSkipWiring.swift
//  Audara Watch App
//
//  The Watch-side decision for ad skipping (PP-3), kept free of AVFoundation so it can be tested:
//  `WatchAudioManager` feeds its existing periodic time observer's ticks here and carries out
//  the answer through its normal seek path. The skip rules themselves live in the shared
//  `AdSkipController`.
//

import Foundation

enum WatchAdSkipWiring {
    /// What to do for one playback tick: the range being skipped and where to seek, or nil.
    /// Audiobooks never skip, and nothing skips while paused.
    static func decide(
        controller: inout AdSkipController,
        time: Double,
        isPlaying: Bool,
        isEpisode: Bool
    ) -> (range: AdRange, target: Double)? {
        guard isEpisode, isPlaying, controller.hasRanges,
              case let .skip(range, target)? = controller.tick(time: time) else { return nil }
        return (range, target)
    }

    /// Ranges to configure for what is loaded: only an episode has any.
    static func rangesToConfigure(isEpisode: Bool, stored: [AdRange]) -> [AdRange] {
        isEpisode ? stored : []
    }

    /// Episodes whose file was replaced on the Watch while the player had them loaded: the loaded
    /// AVPlayerItem still holds the OLD file, so ranges (which fit the new one) must not be
    /// applied until a fresh item is created from the new file.
    struct ReplacedFileGuard: Equatable {
        private(set) var marked = Set<UUID>()

        /// A file for `id` arrived; marks it when that episode is the loaded one. Returns true if marked.
        @discardableResult
        mutating func fileArrived(id: UUID, loadedEpisodeID: UUID?) -> Bool {
            guard loadedEpisodeID == id else { return false }
            marked.insert(id)
            return true
        }

        func isSuppressed(_ id: UUID) -> Bool { marked.contains(id) }

        /// A fresh player item was created from the file on disk: it matches the stored ranges.
        mutating func itemCreated() { marked.removeAll() }
    }

    /// How long the "Ad skipped · Undo" overlay stays up.
    static let overlayDuration: TimeInterval = 5
}
