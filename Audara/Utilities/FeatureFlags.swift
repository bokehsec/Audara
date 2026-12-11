//
//  FeatureFlags.swift
//  Audara
//
//  Centralized feature flag management
//

import Foundation

/// Global feature flags for controlling app functionality
enum FeatureFlags {
    /// Master switch for all podcast functionality (Podcasts + Discover tabs,
    /// podcast rows on Home, feed refresh, and related UI).
    ///
    /// Set to `false` to present Audara as a simple, audiobook-only app. All
    /// podcast code, services, and Core Data entities remain intact and
    /// compiled — they are simply unreachable from the UI, so this switch is
    /// fully reversible with no data or schema changes.
    static let podcastsEnabled = true

    /// Enables podcast playlist library UI and playback queue behavior.
    static let playlistsEnabled = true

    /// Master switch for all Watch sync functionality
    /// Set to `false` to completely disable Watch connectivity, sync, and UI elements
    /// Set to `true` to enable Watch features
    static let watchSyncEnabled = true

    /// Diagnostics screen (Settings → Diagnostics) and automatic log capture on iPhone.
    /// On for all builds, including TestFlight, while Audara is in testing. Set to `false`
    /// (and `WatchFeatureFlags.diagnosticsEnabled`) before public release.
    static let diagnosticsEnabled = true

    /// Storyteller import and progress sync (docs/planning/2026-09-24-storyteller-selective-import-implementation-plan.md).
    /// Hides the entry points only: stored links and queued sync work are never erased by
    /// turning this off, so the feature can be re-enabled without data loss.
    /// On in all builds, including TestFlight, so testers can validate it (ST-08).
    /// Decide before public release whether it stays on.
    static let storytellerEnabled = true

    /// PinePods linking and play-state sync (Settings › PinePods). Hides the entry points only:
    /// with no account connected the feature does no work and makes no network calls.
    static let pinepodsEnabled = true
}
