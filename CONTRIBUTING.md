# Contributing to Audara

Bug reports, ideas and pull requests are welcome. For anything bigger than a fix, open an issue first so we can agree on the approach before you spend time on it.

## Setting up

- Xcode 16 or later. Targets are iOS 18.0 and watchOS 10.0.
- `cp Secrets.xcconfig.example Secrets.xcconfig` and add a free Podcast Index key from https://api.podcastindex.org.
- In Xcode, set your own signing team and bundle identifiers on each target to run on a device. Do not commit those changes.

## Checks

Build both schemes before opening a pull request:

```bash
xcodebuild -project Audara.xcodeproj -scheme Audara build
xcodebuild -project Audara.xcodeproj -scheme "AudaraWatchApp Watch App" build
```

Run the tests for the parts you touched. `xcodebuild test` needs a simulator you choose (see `-showdestinations`):

```bash
xcodebuild -project Audara.xcodeproj -scheme Audara \
  -destination 'platform=iOS Simulator,name=<an iPhone simulator>' test
xcodebuild -project Audara.xcodeproj -scheme "AudaraWatchApp Watch App" \
  -destination 'platform=watchOS Simulator,name=<a Watch simulator>' test
```

`scripts/run-smoke.sh [ios|watch]` runs a quick subset. `AGENTS.md` and the `AGENTS.md` files in the source folders describe the architecture, invariants and which tests cover which area.

## Conventions

- Match the code around you. Comments say why, not what.
- Add tests for service and sync logic.
- One short, plain commit line.
- Do not commit `Secrets.xcconfig`, signing changes (`DEVELOPMENT_TEAM`, provisioning) or build output.
- New Swift files must be added to the Xcode project and the right targets.
- No new dependencies without a reason stated in the pull request.
- Changes that touch phone and Watch sync need care: describe how you tested them (devices or simulators, what you did, what you saw).

## License

By contributing, you agree that your contribution is licensed under the same terms (PolyForm Noncommercial 1.0.0), and that the maintainer may also distribute it as part of Audara's App Store and TestFlight releases.
