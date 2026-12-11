# Audara

Audara is an audiobook and podcast player for iPhone, iPad and Apple Watch. It plays your own audio files and podcasts from RSS feeds, keeps downloads for offline listening, and plays on the Apple Watch without the phone nearby.

The source is available under the PolyForm Noncommercial licence (see [Licence](#licence)). It is source-available, not open source in the OSI sense.

## Screenshots

<p>
  <img src="docs/screenshots/home.png" alt="Home screen with Continue Listening and On Deck" width="170">
  <img src="docs/screenshots/podcast.png" alt="Podcast show page with its episode list" width="170">
  <img src="docs/screenshots/podcast-player.png" alt="Podcast episode player" width="170">
  <img src="docs/screenshots/audiobooks.png" alt="Audiobook library with progress filters" width="170">
  <img src="docs/screenshots/player.png" alt="Audiobook player with chapter progress, speed, sleep timer, chapters and bookmarks" width="170">
</p>

Podcast names and artwork belong to their publishers and are shown only to illustrate the app. The audiobooks are sample files with placeholder covers.

## Features

- **Audiobooks:** import audio files from the Files app, chapters, bookmarks, resume where you left off, background playback with Lock Screen and Control Center controls.
- **Podcasts:** subscribe by RSS URL or search (Podcast Index, with an iTunes fallback), browse charts and categories, stream or download episodes, import subscriptions from OPML, background refresh.
- **Playlists:** playlists, including system smart playlists such as On Deck.
- **Playback controls:** per-book and per-show playback speed (0.5x to 2x), sleep timer, skip intervals and resume rewind in Settings.
- **Apple Watch:** audiobooks and podcast episodes sync from the phone over WatchConnectivity and play standalone on the watch; Digital Crown volume; a watch complication; playback speed and position sync between phone and watch.
- **iPad:** a wide, split-view layout.
- **Storyteller (optional):** connect to your own Storyteller server, import books as local audiobooks, and sync progress back.
- **PinePods (optional):** link your own PinePods server to sync play position and played state, and skip ads in shows you choose (needs the AI add-on on your PinePods server).
- **Backup and export:** export and import library data, and metadata-only backups to your iCloud Drive (audio files are not backed up).
- **Diagnostics (optional, off by default):** see [Privacy](#privacy).

## Requirements

- Xcode 16 or later (the project was last upgraded with Xcode 16.0; recent Xcode versions work)
- iOS and iPadOS 18.0 or later
- watchOS 10.0 or later
- An Apple developer account (a free one is enough to run on your own devices)

## Building

1. Clone the repository:
   ```bash
   git clone https://github.com/bokehsec/Audara.git
   cd Audara
   ```
2. Create your secrets file and add a free Podcast Index API key and secret from https://api.podcastindex.org:
   ```bash
   cp Secrets.xcconfig.example Secrets.xcconfig
   ```
   `Secrets.xcconfig` is ignored by git. Without a key, Podcast Index search fails and the app falls back to iTunes search; the rest of the app does not need it.
3. Open `Audara.xcodeproj` in Xcode. For each target (Audara, the Watch app and the complication), set your own signing team and your own bundle identifiers. The ones in the project (`com.audara.app` and its children) belong to the maintainer's account.
4. Swift packages resolve automatically (FeedKit).

From the command line:

```bash
# iPhone app
xcodebuild -project Audara.xcodeproj -scheme Audara -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/XcodeDerivedData build

# Watch app
xcodebuild -project Audara.xcodeproj -scheme 'AudaraWatchApp Watch App' -configuration Debug \
  -destination 'generic/platform=watchOS Simulator' -derivedDataPath build/XcodeDerivedData build
```

## Running tests

Tests need a simulator you have installed. List the choices with `xcodebuild -project Audara.xcodeproj -scheme Audara -showdestinations`, then:

```bash
xcodebuild -project Audara.xcodeproj -scheme Audara \
  -destination 'platform=iOS Simulator,name=<an iPhone simulator>' test

xcodebuild -project Audara.xcodeproj -scheme 'AudaraWatchApp Watch App' \
  -destination 'platform=watchOS Simulator,name=<a Watch simulator>' test
```

`scripts/run-smoke.sh [ios|watch]` runs a small, fast subset (it expects `xcpretty` and specific simulator names; edit them to match yours).

## Project structure

```
Audara/                          iPhone and iPad app
  Services/                      audio, sync, import, podcasts, Storyteller, PinePods, diagnostics
  ViewModels/                    observable state for views
  Views/                         SwiftUI views
  Models/                        Core Data model and managed-object classes
  Utilities/                     artwork cache, feature flags, helpers
AudaraWatchApp Watch App/        Apple Watch app
AudaraComplication/              Watch complication
AudaraTests/                     iPhone unit tests
AudaraWatchApp Watch AppTests/   Watch unit tests
AudaraWatchApp Watch AppUITests/ Watch UI tests
scripts/                         smoke-test runner and asset helpers
ci_scripts/                      Xcode Cloud hook (maintainer's release builds)
AGENTS.md                        architecture notes and invariants (also useful to people)
```

## Privacy

- No accounts and no analytics. Your library stays on your devices.
- The app talks to the network for the things you ask for: podcast feeds and episode downloads, Podcast Index and iTunes searches and charts, and the Storyteller or PinePods server if you connect one.
- Remote logging is off by default. If you turn it on (Settings, Diagnostics), the iPhone sends its diagnostic log, the Watch log it receives, timing measurements and Apple crash and launch reports only to the server address you enter. Logs can include podcast, episode and book titles and file names; passwords, tokens and URL queries are removed. Nothing is sent to anyone else.

## Contributing

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Security

Report vulnerabilities privately; see [SECURITY.md](SECURITY.md).

## Licence

PolyForm Noncommercial 1.0.0 — free to use, modify and share for non-commercial purposes; selling it or using it commercially is not permitted. See [LICENSE.md](LICENSE.md).

Required Notice: Copyright (c) 2025-2026 bokehsec (https://github.com/bokehsec/Audara)

The "Audara" name and icon are not licensed for use in redistributed builds on app stores. If you publish a fork, please rename it and use your own icon.

Third-party: [FeedKit](https://github.com/nmdias/FeedKit) (MIT) via Swift Package Manager.
