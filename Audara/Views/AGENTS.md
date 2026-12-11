# Views Guide

## Purpose

- `Audara/Views/` contains iPhone SwiftUI screens and shared visual primitives.
- Most regressions here come from breaking the row system, progress math, or player/layout coordination rather than from large architectural changes.

## High-Value Ownership

- `MartianTheme.swift`: source of truth for row surfaces, list scaffolding, spacing tokens, and mini-player clearance helpers.
- `FullScreenPlayerView.swift`, `MiniPlayerView.swift`, `AudioProgressSlider.swift`: player UI and scrubber behavior.
- `HomeContentView.swift` and `HomeFeedRows.swift`: Continue Listening and On Deck composition.
- `EpisodeListView.swift`, `PodcastDetailView.swift`, `PodcastSubscriptionsView.swift`, `PodcastDiscoveryView.swift`: podcast browsing and list layouts.
- `SyncDiagnosticsView.swift`, `SyncErrorSheet.swift`, `WatchSyncSettingsView.swift`, `AudiobookSegmentSyncView.swift`: sync-facing surfaces.

## Common Change Bundles

- If a player screen changes, inspect `FullScreenPlayerView.swift`, `MiniPlayerView.swift`, `AudioProgressSlider.swift`, and the matching view model/service.
- If Home or On Deck changes, inspect `HomeContentView.swift`, `HomeFeedRows.swift`, `Audara/Services/PodcastService.swift` (system smart playlist for `SmartPlaylistSystemKey.onDeck`), and `AudaraTests/PlayerArtworkTests.swift` plus `SerialPodcastOrderingTests.swift`.
- If podcast row/list behavior changes, inspect `EpisodeListView.swift`, `PodcastDetailView.swift`, `PodcastSubscriptionsView.swift`, and serial-ordering tests.
- If sync UI changes, inspect the matching service in `Audara/Services/` before changing labels or state assumptions.

## Local Invariants

- Follow the row pattern in `MartianTheme.swift`:
- Row components end with `.martianRowSurface(...)`.
- `List` rows use `.martianSeparatorListRow()` or the explicit `martianListRowInsetsRegular` + hidden separator + clear background combination.
- `ScrollView` row stacks use `MartianTheme.Layout.listCardGap` and `listRowInsetHorizontal`; do not add extra row-level vertical padding on top of `martianRowSurface`.
- Guard `duration > 0` before any progress or percentage calculation.
- `LazyVStack` does not support `.onDelete`; keep deletion in `List`, `swipeActions`, or explicit controls.
- Scroll-based screens that sit above the mini player should use `.martianMiniPlayerClearance()`.
- Never fetch, traverse a relationship, or resolve a smart playlist inside a `body` or a computed property read by a body. Publish value snapshots from the view model instead. Applies to new and changed screens; known remaining offenders are listed in the root `AGENTS.md` "Render-Time Data Access" invariant.

## Path Traps

- Do not treat backup files as live source when searching or editing.

## Verification

- Docs-only changes in this folder: manual review is enough.
- Source changes: build both app targets.
- Player artwork / Home feed regressions: run `AudaraTests/PlayerArtworkTests.swift`.
- Serial ordering or podcast list behavior: run `AudaraTests/SerialPodcastOrderingTests.swift`.
- Playback controls / scrubber behavior: run `AudaraTests/AudioManagerVolumeModeTests.swift` when view changes depend on playback state or volume mode.
