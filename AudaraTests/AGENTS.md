# Tests Guide

## Purpose

- `AudaraTests/` is the main focused regression suite for iPhone-side services, persistence, sync, ordering, storage, and some Home/player behavior.
- Use the narrowest relevant test file first, then expand only if the change crosses subsystems.

## Test Map

- `AudioManagerVolumeModeTests.swift`: player volume always 1.0 after setup, setVolume clamping, timeline publishing, multipart playback context.
- `SleepTimerMathTests.swift`: sleep timer math and shared volume helper behavior.
- `AudiobookImportServiceTests.swift`: import concurrency and library import workflow.
- `WatchConnectivityManagerTests.swift`: message parsing, playback restore context, watch-app availability gating.
- `WatchSyncCoordinatorAuditRemediationTests.swift`: sync-state remediation, reconciliation helpers, manifest/fingerprint behavior, cleanup paths.
- `StorageMaintenanceTests.swift`: podcast storage maintenance, readiness protection, backup exclusion, background workflow.
- `SerialPodcastOrderingTests.swift`: serial-vs-episodic ordering.
- `PlayerArtworkTests.swift`: artwork loading and cache behavior.
- `PlayerArtworkTests.swift` also contains `HomeOnDeckTests`; do not miss those when changing Home or On Deck behavior.
- `ChecksumHelperTests.swift`: digest helper behavior.
- `RemoteLogTests.swift`: opt-in remote logging — redaction, endpoint parsing, off-by-default, delivery with `product`/level/category, retry and rejected batches, spool restart, shared iPhone/Watch switch, Watch snapshot relay de-duplication. Portable (Foundation only).

## Common Bundles

- Watch sync/connectivity changes: run `WatchConnectivityManagerTests.swift` and `WatchSyncCoordinatorAuditRemediationTests.swift` together. *(Note: `WatchSyncCoordinatorEpisodeRemovalTests.swift` was deleted as part of the On Deck retirement and is no longer part of this bundle.)*
- Audio/playback changes: run `AudioManagerVolumeModeTests.swift` and `SleepTimerMathTests.swift`.
- Import/persistence changes: run `AudiobookImportServiceTests.swift`.
- Podcast ordering / On Deck / Home feed changes: run `SerialPodcastOrderingTests.swift` and the Home tests inside `PlayerArtworkTests.swift`.
- Storage/download changes: run `StorageMaintenanceTests.swift`.

## Local Rules

- If a source change affects phone/watch behavior, the repo still requires building both app targets even if only iOS tests ran.
- Prefer adding targeted regression coverage near the touched subsystem instead of broad snapshot-style tests.
- Keep test assumptions aligned with current implementation reality: local persistence, CloudKit disabled, phone/watch sync through WatchConnectivity.

## Verification

- Docs-only changes in this folder: manual review is enough.
- Source changes: run the narrow test bundle above, then build both app targets.
