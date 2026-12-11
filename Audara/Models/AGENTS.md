# Models Guide

## Purpose

- `Audara/Models/` holds the Core Data schema, NSManagedObject types, and a few small shared model helpers.
- Treat the data model as a contract with Services, Tests, and the watch sync state machine.

## High-Value Ownership

- `DataModel.xcdatamodeld/`: source of truth for entity shape, defaults, relationships, and model versions.
- `WatchSyncState.swift` and `SegmentSyncState.swift`: persistent phone-side sync state for audiobooks, episodes, and segments.
- On Deck: a system smart playlist (`SmartPlaylistSystemKey.onDeck`) resolved via `SmartPlaylistResolver`, not a curated entity. The legacy `OnDeckItem` entity was dropped from the schema in `SchemaCleanupVersion` (2026-07-31). The On Deck attributes on `Podcast`/`Episode` remain and are live (archive behavior + import/export back-compat).
- `Audiobook.swift`: only convenience extensions; it is not a full map of every property the app uses.
- `Playable.swift`, `PlaybackCompletionPolicy.swift`: cross-layer playback contracts.

## Common Change Bundles

- If you change sync-state entities or defaults, inspect `Audara/Services/WatchSyncCoordinator.swift`, `Audara/Services/SyncErrorHandling.swift`, and `Audara/Services/WatchConnectivityManager.swift`.
- If you change On Deck behavior, inspect `Audara/Services/PodcastService.swift` (system smart playlist definition for `SmartPlaylistSystemKey.onDeck`), `SmartPlaylistResolver`, and `AudaraTests/SerialPodcastOrderingTests.swift`.
- If you change audiobook or episode persistence fields, inspect `Audara/Services/PersistenceController.swift`, import logic, and player-progress writers.

## Local Invariants

- Create a new model version for schema changes. Do not rewrite older versions in place and do not hand-edit `.pkgf` files.
- Active schema defaults `WatchSyncState.state` and `SegmentSyncState.state` to `idle`; keep new sync logic aligned with that.
- `lastTransferId` is persisted transfer identity used for reconciliation and must clear on terminal states.
- Code outside this folder still uses KVC in places, especially around audiobook/sync access. Do not assume every field is accessed through generated Swift properties only.
- `ExternalLinksVersion` (2026-09-24) adds `ExternalBookLink`, `ExternalSyncMutation`, and `ExternalImportJob` for Storyteller-linked imports, plus the optional `Audiobook.externalLink` (Cascade). No uniqueness constraints (they block future CloudKit); identity is enforced by `ExternalLinkRepository`. Ordinary local books have no link and must never produce network work.
- `PlaybackSpeedVersion` (2026-09-27) adds optional `Audiobook.customSpeed` (default 1.0). Playback speed is remembered per audiobook and per podcast show (`Podcast.customSpeed`, shared by all its episodes); `AudioManager` reads it on load and writes it in `setPlaybackRate`. The Watch keeps per-book/per-show speeds in UserDefaults (`watch_playback_speeds_v2`). `PlaybackSpeedSync` syncs them both ways as a full map over `transferUserInfo` (action `playbackSpeeds`, replacing undelivered maps); newest change per key wins, with phone-side timestamps in UserDefaults (`playback_speed_updated_at_v1`).
- The four historically non-optional Nullify relationships (`WatchSyncState.audiobook`, `AudiobookSegment.audiobook`, `Chapter.audiobook`, `Download.episode`) were made `optional="YES"` in `SchemaCleanupVersion` (2026-07-31) per the AGENTS.md schema invariant. `AudaraTests/StoreMigrationTests.swift` must pass before any future model version ships.

## Path Traps

- Stay inside `DataModel.xcdatamodeld/` for schema work; legacy version artifacts are still present there.

## Verification

- Docs-only changes in this folder: manual review is enough.
- Schema or persistence changes: build both app targets.
- Import/persistence changes: run `AudaraTests/AudiobookImportServiceTests.swift`.
- Sync-state changes: run `AudaraTests/WatchConnectivityManagerTests.swift` and `AudaraTests/WatchSyncCoordinatorAuditRemediationTests.swift`.
- On Deck entity changes: run `AudaraTests/SerialPodcastOrderingTests.swift`.
