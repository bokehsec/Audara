//
//  Playlist+WatchSyncProgress.swift
//  Audara
//
//  Playlist-level rollup of per-episode Apple Watch sync state, used to show
//  sync progress in the playlist library row.
//

import Foundation

/// A coarse summary of how far a `syncToWatch` playlist has progressed toward being
/// fully available on the Apple Watch.
///
/// This aggregates the per-episode `EpisodeWatchSyncState` for the same capped set of
/// episodes the transfer queue and authoritative library list use
/// (`Playlist.watchSyncEpisodes(limit:)`), so the number the user sees matches what the
/// Watch will actually hold.
enum PlaylistWatchSyncProgress: Equatable {
    /// The playlist is not marked to sync to the Watch. No indicator should show.
    case notSyncing
    /// Marked to sync, but there is nothing to transfer yet (empty playlist, or every
    /// episode filtered out). Treated as "up to date" for display purposes.
    case empty
    /// Every episode that should be on the Watch has been confirmed on the Watch.
    case complete(total: Int)
    /// Some episodes are still queued or transferring.
    case syncing(completed: Int, total: Int)
    /// At least one episode failed to sync and is not currently being retried into success.
    case failed(completed: Int, total: Int)

    /// Fraction 0…1 of episodes confirmed on the Watch, for a progress ring/bar if ever needed.
    var fraction: Double {
        switch self {
        case .notSyncing, .empty:
            return 0
        case .complete:
            return 1
        case let .syncing(completed, total), let .failed(completed, total):
            guard total > 0 else { return 0 }
            return Double(completed) / Double(total)
        }
    }

    /// Short label for the playlist row meta line (e.g. "On Watch", "3 of 5 on Watch").
    /// `nil` when nothing should be shown (`notSyncing`).
    var shortLabel: String? {
        switch self {
        case .notSyncing:
            return nil
        case .empty, .complete:
            return "On Watch"
        case let .syncing(completed, total):
            return "\(completed) of \(total) on Watch"
        case let .failed(completed, total):
            return "\(completed) of \(total) · Sync issue"
        }
    }

    /// Whether an indicator should be shown at all for this playlist row.
    var isVisible: Bool {
        if case .notSyncing = self { return false }
        return true
    }
}

extension Playlist {
    /// Rolls up the per-episode Watch sync state for this playlist into a single summary.
    ///
    /// Runs on the same context/thread as the caller (the playlist row builds it on the
    /// main-actor view context, consistent with `itemCount` / `knownDuration`).
    var watchSyncProgress: PlaylistWatchSyncProgress {
        guard syncToWatch else { return .notSyncing }

        let limit = AppPreferences.watchPlaylistSyncLimit()
        let episodes = watchSyncEpisodes(limit: limit, caller: .playlistSummary)
        let total = episodes.count
        guard total > 0 else { return .empty }

        var completed = 0
        var hasFailure = false

        for episode in episodes {
            switch (episode.watchSyncState?.state ?? "idle").lowercased() {
            case "completed":
                completed += 1
            case "error":
                hasFailure = true
            default:
                break
            }
        }

        if completed == total {
            return .complete(total: total)
        }
        if hasFailure {
            return .failed(completed: completed, total: total)
        }
        return .syncing(completed: completed, total: total)
    }
}
