# Watch App Guide

## Purpose

- `AudaraWatchApp Watch App/` is the standalone watchOS app: local playback, watch storage, watch persistence, watch UI, and watch-side `WCSession` handling.
- The watch app is tightly coupled to phone-side sync, but the local playback engine and received-file ingest live here.

## High-Value Ownership

- `WatchViewModel.swift`: shared watch state hub, playback-centric behavior, WCSession bootstrap, status-request setup, volume control, storage monitoring, audio manager observers, and crown input handling.
- `WatchViewModel+Connectivity.swift`: message parsing and routing (`handleMessage`, lane-based and legacy processing), reply handling, outbound messaging helpers (`sendMessage`, `makeRemoteTransportControlMessage`), remote state sync, display interpolation, and synced preferences.
- `WatchViewModel+Library.swift`: Continue Listening, local library browsing, local episode/audiobook loading, authoritative library pruning, delete flows, and episode completion/position notification.
- `WatchViewModel+Transfers.swift`: `WCSessionDelegate` callbacks (`session(_:didReceive:)`, `session(_:didReceiveMessage:)`, `session(_:didReceiveUserInfo:)`, `session(_:didReceiveApplicationContext:)`, `sessionReachabilityDidChange`), transfer progress/error/retry handling, file receive confirmation and error sends, artwork backfill, and persistence/restore of watch snapshots.
- `WatchAudioManager.swift`: local watch playback engine, completion handling, progress updates, outbound playback-state notifications.
- `WatchFileIngestor.swift`: heavy file ingest path for received `WCSessionFile` items; runs off the main actor.
- `WatchPersistenceManager.swift` and `WatchStorageManager.swift`: local storage, quota checks, and file inventory.
- `WatchContentView.swift` and `WatchRouter.swift`: main navigation and screen composition.
- `WatchSyncStatusChip.swift`, `WatchSyncQueueView.swift`, `WatchSyncDiagnosticsView.swift`: watch-side sync presentation.

## Common Change Bundles

- If `WatchViewModel+Connectivity.swift` changes around messaging or session setup, inspect phone-side `Audara/Services/WatchConnectivityManager.swift` and `WatchSyncCoordinator.swift`.
- If `WatchViewModel.swift` changes around playback or mode switching, inspect `WatchAudioManager.swift`, `AudioSessionHelper.swift`, `WatchMediaPlayerManager.swift`, and the player surfaces in `WatchContentView.swift`.
- If `WatchViewModel+Library.swift` or `WatchViewModel+Transfers.swift` changes around file receive or storage, inspect `WatchFileIngestor.swift`, `WatchStorageManager.swift`, `WatchPersistenceManager.swift`, and watch sync UI.
- If navigation changes, inspect `WatchContentView.swift`, `WatchRouter.swift`, and the destination views together.

## Local Invariants

- Interactive phone/watch messages are timestamp-based. Preserve `timestamp` fields when adding or changing actions.
- Guard `session.isReachable` before interactive sends; durable file transfer and later confirmation are separate paths.
- Keep heavy file I/O in `WatchFileIngestor`. `WatchViewModel+Transfers.swift` should stay a thin handoff plus UI-state update around `session(_:didReceive:)`.
- Keep playback engine behavior in `WatchAudioManager` instead of duplicating it inside `WatchViewModel.swift`.
- Keep cross-file `WatchViewModel` refactors responsibility-based: shared state in `WatchViewModel.swift`, messaging in `+Connectivity`, browsing in `+Library`, transfer/runtime support in `+Transfers`.

## Path Traps

- Ignore `@eaDir` thumbnail trees under assets.
- Ignore `.DS_Store` files in this directory and its asset catalogs.

## Verification

- Docs-only changes in this folder: manual review is enough.
- Source changes: build both app targets, with watchOS build treated as required.
- Watch playback or connectivity changes should also run the relevant iOS-side sync tests in `AudaraTests/`.
- If a later task adds watch test coverage here, prefer running that focused watch test target before broader suites.
