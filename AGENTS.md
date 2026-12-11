# Repository Guidelines

## Project Overview

**Audara** is an iOS and Apple Watch audiobook player with cross-device synchronization.

**Stack:**
- iOS: SwiftUI + Core Data + CloudKit plumbing present, sync intentionally disabled
- Watch: Standalone watchOS app with WatchConnectivity
- Audio: AVFoundation + MediaPlayer framework
- Sync: WatchConnectivity + segment-based sync + conflict resolution

**Status:** iOS player with Watch companion. Volume control, Watch sync, variable speed, sleep timer implemented. CloudKit re-enablement is planned for the future but is **not active today**.

---

## Current State (Critical)

- CloudKit sync is intentionally disabled in the current product state
- Do not re-enable CloudKit, add CloudKit entitlements/capabilities, or change the persistence stack to turn sync back on unless the user explicitly asks for CloudKit work
- If a task touches persistence or sync, preserve the current disabled state

---

## Where to work

Active source: `Audara/`, `AudaraWatchApp Watch App/`, `AudaraComplication/`, `AudaraTests/`, `AudaraWatchApp Watch AppTests/`, `AudaraWatchApp Watch AppUITests/`, `scripts/`.

Generated or local-only, do not commit: `build/`, `.build/`, `.swiftpm/`, `.swift-module-cache/`, `tmp/`, `Secrets.xcconfig`.

Do not create new top-level project folders without a reason.

---

## Build Commands

```bash
# iOS
xcodebuild -project Audara.xcodeproj -scheme Audara build

# watchOS
xcodebuild -project Audara.xcodeproj -scheme "AudaraWatchApp Watch App" build
```

Build **both** targets after every change. Treat any error as blocking.

### Canonical Test Commands

Use these as the default verification commands for automated runs:

```bash
# List valid destinations first if needed
xcodebuild -project Audara.xcodeproj -scheme Audara -showdestinations
xcodebuild -project Audara.xcodeproj -scheme "AudaraWatchApp Watch App" -showdestinations

# iOS unit tests (preferred simulator destination when available)
xcodebuild \
  -project Audara.xcodeproj \
  -scheme Audara \
  -destination 'platform=iOS Simulator,name=<an iPhone simulator you have>' \
  test

# watchOS tests (preferred simulator destination when available)
xcodebuild \
  -project Audara.xcodeproj \
  -scheme "AudaraWatchApp Watch App" \
  -destination 'platform=watchOS Simulator,name=<a Watch simulator you have>' \
  test
```

Destination rules:
- Prefer simulator destinations for repeatable agent runs
- Choose any installed simulator from the `-showdestinations` output
- For build-only verification, simulator or device destinations are both acceptable if the scheme resolves cleanly

---

## Project Structure

- `Audara/` — iOS app source
  - `Services/` — Business logic, audio, sync, networking
  - `ViewModels/` — Observable state for views
  - `Views/` — SwiftUI views
  - `Models/` — Core Data model + NSManagedObject subclasses
  - `Utilities/` — Shared helpers (FeatureFlags, ArtworkCache, PerformanceLogging, HTMLToAttributedString)
  - `Assets.xcassets/`, `Preview Content/`
- `AudaraWatchApp Watch App/` — watchOS app source
- `AudaraComplication/` — watch complication target
- `AudaraTests/`, `AudaraWatchApp Watch AppTests/`, `AudaraWatchApp Watch AppUITests/` — XCTest targets
- `Audara.xcodeproj/` — Xcode project
- `scripts/` — Build and utility scripts

---

## Architecture — Read the Local Guides First

This file provides project-wide rules. For subsystem detail, file ownership, and change bundles, go here first:

| Guide | Covers |
|---|---|
| `Audara/Services/AGENTS.md` | Playback, persistence, phone/watch sync, import, podcast, startup coordination |
| `Audara/Models/AGENTS.md` | Core Data schema, sync-state entities, model versioning |
| `AudaraWatchApp Watch App/AGENTS.md` | Watch app: local playback, WCSession handling, storage, ingest |
| `AudaraWatchApp Watch AppTests/AGENTS.md` | Watch test target: what each test file covers and when to run it |


### Persistence (Critical)

`PersistenceController.swift` uses **`NSPersistentContainer`** (not CloudKit). CloudKit sync is intentionally disabled. `CloudKitSyncManager.swift` exists but is dead code (`isCloudKitEnabled = false`).

Current Core Data model version: check `Audara/Models/DataModel.xcdatamodeld/.xccurrentversion`.

---

## Critical Invariants

### Volume Control
Watch volume uses `WKInterfaceVolumeControl` (native WatchKit control) which controls the iPhone's system volume directly via the Digital Crown. Apple handles all Watch↔Phone volume communication internally — no custom WatchConnectivity messages needed.

`AVPlayer.volume` / `queuePlayer.volume` is an internal fade multiplier only:
- Always 1.0 during normal playback (system volume controls output)
- Ramped down during sleep timer fade-out
- Restored to 1.0 on fade cancel, timer stop, or next track

**Rules:**
1. `player.volume` must always be 1.0 during normal playback — never set it for user volume control
2. System volume is the single source of truth — controlled by hardware buttons and `WKInterfaceVolumeControl`
3. Sleep fade uses `player.volume` as an internal multiplier only — never treat it as user volume
4. Avoid competing audio session activations

**Key files:** `VolumeControl.swift` (Watch native control), `AudioManager.swift` (sleep fade via `player.volume`), `WatchAudioManager.swift` (Watch-side sleep fade)

### Background Playback
All of the following must hold simultaneously:
- `Info.plist` must contain `UIBackgroundModes` → `audio`
- Audio session: `.playback` category + `.spokenAudio` mode + `setActive(true)` — configured in `AudioSessionHelper.swift`
- `beginReceivingRemoteControlEvents()` must be called in `AudioManager.init()`
- `MPNowPlayingInfoPropertyPlaybackRate` must be `0.0` when paused, actual rate when playing
- Time observer (0.2s interval) in `setupPlayer()` must be active — without it background playback appears frozen
- Interruption handler must pause on `.began`, check `shouldResume` on `.ended`
- Route change handler must pause on `.oldDeviceUnavailable` (headphone disconnect)

### Audio Session Lifecycle
- `setupPlayer()` is `@MainActor` — must run on main thread
- Old playerItem observers must be removed before adding new ones in `setupPlayer()`
- `cleanup()` must deactivate session with `.notifyOthersOnDeactivation` and remove ALL observers
- `pause()` must save currentTime to Core Data before returning

### Core Data & Swift Patterns
- Many `Audiobook` properties use KVC (`value(forKey:)`) — do not assume Swift property access works
- `@MainActor` classes (e.g. `WatchSyncCoordinator`, `AudiobookImportService`): use `viewContext` directly — do NOT wrap in `context.perform {}`
- `MainActor.run {}` closures: `return` only exits the closure, not the enclosing function — use return value or throw
- `SegmentSyncState.state` initial value is `"idle"` (not `"pending"`) to match the state machine

### Schema Invariants
- Relationship `optional` and `deletionRule` must be consistent: `deletionRule="Nullify"` requires `optional="YES"`. A non-optional relationship with Nullify deletion can be set to nil during cross-context merges, crashing sync code.
- Schema changes require a new model version (Xcode: Editor → Add Model Version) — never edit an existing version in place
  - Lightweight migration: adding optional attributes, changing `optional="NO"` to `optional="YES"`
  - Non-lightweight migration: removing attributes, changing types, adding non-optional attributes without defaults
- `SegmentSyncState.lastTransferId` — persistent transfer ID; set on transfer start, cleared on `completed`/`error`/`idle` transitions

### SwiftUI Gotchas
- `LazyVStack` does NOT support `.onDelete` — use `List`, `.swipeActions`, or `.contextMenu`
- `.alert(isPresented: .constant(...))` creates stuck alerts — use `Binding(get:set:)` instead
- Always guard `duration > 0` before dividing (prevents `Int(Double.infinity)` crash)

### Render-Time Data Access (Critical)

Never perform Core Data work while SwiftUI is drawing. A SwiftUI `body`, a row/card view, or any computed property read by a body must not fetch, traverse a managed-object relationship, or resolve a smart playlist. This work runs on the main thread on every render and is the root cause of the measured UI hitches.

**Rule:** publish plain value snapshots (IDs and scalars) from a view model or a background context, and render those. Reference implementations: `PodcastViewModel.scheduleListSnapshot` → `PodcastService.listSnapshot` (background `performBackgroundTask`), `PlaylistRowSnapshot`, `PlaylistDetailSnapshot`, and the background Home snapshots in `HomeViewModel`.

**Scope:** applies to new and changed screens. Existing screens are migrated incrementally — do not assume the whole app complies yet.

**Known remaining offenders:**
- Lower priority (fetch on `onAppear`/action, not in a body): `AudiobookSegmentSyncView`, `WatchSyncSettingsView`, `SyncDiagnosticsView`, `SettingsView`.

When touching any of these, convert the lookup to a snapshot rather than adding another render-time query.

### MartianTheme Row Layout (every content row must follow this)
Defined in `MartianTheme.swift`. Violations cause inconsistent spacing and backgrounds across screens.

1. Row component ends with `.martianRowSurface()` — never manually apply padding + background + cornerRadius
2. **In a `List`:** `.martianListRowInsetsRegular()` + `.listRowSeparator(.hidden)` + `.listRowBackground(Color.clear)`, List uses `.martianListScaffold()`
3. **In a `ScrollView/VStack`:** `VStack(spacing: MartianTheme.Layout.listCardGap)` + `.padding(.horizontal, MartianTheme.Layout.listRowInsetHorizontal)` — no extra `.padding(.vertical)` on the row
4. **Flush artwork rows:** `.martianRowSurface(flushArtwork: true)`

When reviewing any new row or card: check for missing `.martianRowSurface()`, hardcoded VStack spacing, and extra padding applied on top of `.martianRowSurface()`.

---

## Development Workflow

### Before Making Changes
1. Verify issue exists: `rg "pattern" --type swift`
2. Review affected services, ViewModels, and views
3. Confirm clean baseline: build both targets before touching anything

### After Every Change
1. Build both iOS and watchOS targets
2. Run the tests for the area you touched (see the fast paths below)
3. Check `git status` so only intended files are included

### Verification Checklist
- **For docs-only changes:** skip app builds only if no source, project, entitlement, or model files changed; otherwise run both builds
- **After AudioManager / AudioSession changes:** Verify background playback (play → lock screen → audio continues + Control Center controls work)
- **After player lifecycle changes:** Verify play/pause/skip from Control Center and Lock Screen
- **After Core Data model changes:** Verify import → play → close → reopen → position restored
- **After Watch sync changes:** Build watchOS target; verify segment transfer flow
- **After UI changes:** Check for division-by-zero with empty audiobooks (duration=0)
- **After volume changes:** Test iPhone hardware volume buttons still work after Watch volume control

### Task-to-Test Fast Paths

Choose the narrowest useful verification in addition to the required builds:
- Audio/playback changes: run `AudaraTests/AudioManagerVolumeModeTests.swift`, then do lock-screen/background playback verification
- Import/persistence changes: run `AudaraTests/AudiobookImportServiceTests.swift` plus restore-position verification
- Watch connectivity/sync changes: run `AudaraTests/WatchConnectivityManagerTests.swift`, `AudaraTests/WatchSyncCoordinatorAuditRemediationTests.swift`, and relevant watchOS tests
- Podcast ordering/list logic changes: run `AudaraTests/SerialPodcastOrderingTests.swift`
- Storage/cleanup changes: run `AudaraTests/StorageMaintenanceTests.swift`
- Artwork/player UI data changes: run `AudaraTests/PlayerArtworkTests.swift`

### Watch Connectivity Pattern
Always guard reachability and include a timestamp for conflict resolution:
```swift
guard session.activationState == .activated && session.isReachable else { return }
let message: [String: Any] = [
    "type": "setVolume",
    "volume": relativeVolume,
    "timestamp": Date().timeIntervalSince1970,
    "source": "watch"
]
```

### Files Commonly Modified Together
- `WatchSyncCoordinator.swift` + `SyncErrorHandling.swift` (extension methods — watch for duplicates)
- `AudioManager.swift` observer lifecycle tied to `setupPlayer()` + `cleanup()` methods

---

## Commit Conventions
One short, plain commit line. Do not commit `Secrets.xcconfig`, signing changes (`DEVELOPMENT_TEAM`, provisioning) or build output.

