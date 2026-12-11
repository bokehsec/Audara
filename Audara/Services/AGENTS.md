# Services Guide

## Purpose

- `Audara/Services/` owns playback, persistence, phone/watch sync, import, podcast download, and app-level coordination.
- Most risky edits here are cross-file even when the change looks local.

## High-Value Ownership

- `AudioManager.swift`: playback engine, progress writes, volume mode, background/remote-control behavior.
- `AudioSessionHelper.swift` and `MediaPlayerManager.swift`: audio session category/mode and Now Playing / transport controls.
- `WatchConnectivityManager.swift`: phone-side `WCSession` bridge, inbound message routing, outbound library/playback sync.
- `WatchSyncCoordinator.swift`: core orchestrator — init, properties, deferred startup, segment transfer management, identity resolution, reconciliation, delegate entry points, security-scoped resources.
- `WatchSyncCoordinator+EpisodeSync.swift`: episode enqueue, prioritize, start-transfer, progress observation, confirmation/error handlers, remove/cancel, `ensurePreferredEpisodeSyncsAreQueued`.
- `WatchSyncCoordinator+WatchCommunication.swift`: all outbound Watch messages — segment manifest, progress, queued/completed notifications for both audiobook and episode lanes.
- `WatchSyncCoordinator+Diagnostics.swift`: orphaned-transfer scavenging, DB active-record checks, integration/testing surface (`getSyncHealthMetrics`, circuit-breaker resumption, testing hooks).
- `SyncErrorHandling.swift`: `SyncError` value type and categorization logic; used by coordinator for error classification.
- `PersistenceController.swift`: current Core Data container setup and store recovery.
- `PodcastService.swift` (system playlists): On Deck is now a system smart playlist driven by `SmartPlaylistSystemKey.onDeck` and resolved via `SmartPlaylistResolver`. The historical `OnDeckService.swift` + `OnDeckItem+Ext.swift` are retired; the transitional `OnDeckItem` entity and `Podcast.includeInOnDeck` / `Podcast.isOnDeckSuppressed` / `Episode.isArchivedFromOnDeck` schema attributes still exist on disk for back-compat and are scheduled for a future schema-drop phase.
- `PodcastDownloadManager.swift`: episode download lifecycle, storage coordination, watch episode enqueue.

## Common Change Bundles

- If `AudioManager.swift` changes, inspect `AudioSessionHelper.swift`, `MediaPlayerManager.swift`, and watch-facing calls in `WatchConnectivityManager.swift`.
- If `WatchSyncCoordinator.swift` changes, inspect all three extension files (`+EpisodeSync`, `+WatchCommunication`, `+Diagnostics`), `SyncErrorHandling.swift`, `WatchConnectivityManager.swift`, and `Audara/Models/WatchSyncState.swift` plus `SegmentSyncState.swift`.
- If episode sync behavior changes, the primary files are `WatchSyncCoordinator+EpisodeSync.swift` and `WatchConnectivityManager.swift`.
- If Watch outbound messaging changes, edit `WatchSyncCoordinator+WatchCommunication.swift` only — do not duplicate message construction in the core coordinator.
- If `WatchConnectivityManager.swift` changes, inspect `WatchSyncCoordinator.swift`, `AudioManager.swift`, and the `SmartPlaylistSystemKey.onDeck` resolution call sites.
- If `PersistenceController.swift` changes, inspect `Audara/Models/DataModel.xcdatamodeld/` and import/sync tests before assuming migration behavior.

## Local Invariants

- CloudKit is disabled today. `PersistenceController` currently uses `NSPersistentContainer`; do not switch it back to CloudKit plumbing unless explicitly asked.
- Watch interactive messages are timestamped and reachability-gated. Keep `timestamp` fields intact when adding or changing watch actions.
- Watch transfer finalization belongs to `WatchSyncCoordinator`; do not mark items `completed` before watch confirmation.
- `lastTransferId` and `updatedAt` are part of sync reconciliation. If you change transfer state transitions, keep those fields coherent.
- Volume is controlled natively via `WKInterfaceVolumeControl` on the Watch. `AudioManager.setVolume(_:)` is used only for sleep fade restore (restoring `player.volume` to 1.0). Do not add bidirectional system-volume sync or relative-volume mode.
- On Deck is a system smart playlist (`SmartPlaylistSystemKey.onDeck`) resolved on demand via `SmartPlaylistResolver`; there is no curated `OnDeckService` recompute bundle. WCM cache invalidation and `sendAuthoritativeLibraryList()` happen at the same call sites that previously called `OnDeckService.recomputeVisibleItemsAndNotifyWatch`.

## Easy Mistakes

- `SyncErrorHandling.swift` is live behavior, not dead helper code.
- `CloudKitSyncManager.swift` still exists, but active persistence is local-only.
- `WatchSyncCoordinator.swift` and `WatchConnectivityManager.swift` are both large hot-path files; search before editing and keep changes surgical.

## Verification

- Docs-only changes in this folder: manual review is enough.
- Source changes: build both app targets.
- Audio/playback: run `AudaraTests/AudioManagerVolumeModeTests.swift` and `AudaraTests/SleepTimerMathTests.swift`, then do lock-screen/background playback checks.
- Import/persistence: run `AudaraTests/AudiobookImportServiceTests.swift`.
- Watch sync/connectivity: run `AudaraTests/WatchConnectivityManagerTests.swift` and `AudaraTests/WatchSyncCoordinatorAuditRemediationTests.swift`.
- Podcast storage / On Deck changes: run `AudaraTests/StorageMaintenanceTests.swift` and `AudaraTests/SerialPodcastOrderingTests.swift`.
