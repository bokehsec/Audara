# Watch Test Target Guide

## Purpose

- `AudaraWatchApp Watch AppTests/` contains unit tests for the watchOS app.
- Run these tests when watch-side behavior changes: local playback, volume control, storage, Continue Listening, sync state, persistence, or message handling.

## Test Files

| File | What it covers | When to run |
|------|----------------|-------------|
| `WatchContinueListeningTests.swift` | Continue Listening item loading, audiobook/episode merging, sorting, cap at 10, position persistence, storage warnings, interruption policy, audio session observer retention across reloads | After changes to `WatchViewModel+Library.swift`, `WatchPersistenceManager`, `WatchStorageManager`, `WatchAudioManager`, or Continue Listening logic |
| `WatchSyncHardeningTests.swift` | Volume clamping (0.2 minimum in local mode), snapshot save/load round-trip, episode sync title resolution from metadata, malformed payload fallbacks | After changes to volume clamping, `WatchPersistenceManager`, episode metadata, or `WatchDataModels` decoding |
| `WatchRemoteConnectionTests.swift` | Remote mode: transfer/download messages don't move the playback bar, optimistic Play/Pause survives stale phone ticks within the 2.5s grace window | After changes to `processTickMessage`, `processLegacyMessage`, `handleLightweightMessage` or remote play intent |
| `AudaraWatchApp_Watch_AppTests.swift` | Crown volume update behavior (detent accumulation, noise floor, idle crown, clamping bounds), remote volume status computation, local episode/audiobook context switching, synced preferences (accent color persistence and rejection) | After changes to crown input handling, volume UI, `playLocalEpisode`/`loadAudiobook` context clearing, or synced preferences |

## Verification

Run the focused watch lane:

```bash
xcodebuild -project Audara.xcodeproj \
  -scheme "AudaraWatchApp Watch App" \
  -destination 'platform=watchOS Simulator,name=Apple Watch Series 11 (46mm)' \
  -only-testing:'AudaraWatchApp Watch AppTests/WatchContinueListeningTests' \
  -only-testing:'AudaraWatchApp Watch AppTests/WatchSyncHardeningTests' \
  -only-testing:'AudaraWatchApp Watch AppTests/AudaraWatchApp_Watch_AppTests' \
  -only-testing:'AudaraWatchApp Watch AppTests/WatchRemoteConnectionTests' \
  test
```

If the preferred simulator is unavailable, use `-showdestinations` and pick the closest installed watchOS simulator.

## Player layout fit

- Player-screen overflow is checked by the UI test `AudaraWatchApp Watch AppUITests/WatchPlayerFitUITests.swift`, which launches the app with the DEBUG-only `-uiTestPlayerFixture` and measures the real controls against the window. (A unit test that measured the page alone against a guessed inset was removed because it passed while the real screen overflowed.) Run it after any change to `WatchContentView` player layout.

## Notes

- These tests use Swift Testing (`import Testing`, `@Test`, `#expect`), not XCTest assertions.
- Some tests are `@MainActor` because `WatchViewModel` is `@MainActor`.
- Tests that create files in the documents directory clean up with `defer` blocks.
- Test state is isolated per test function; there is no shared mutable fixture.
