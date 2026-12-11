import SwiftUI

/// Keys used for persisted application-wide preferences.
enum AppPreferenceKey {
    static let preferredTheme = "preferredTheme"
    static let skipForwardInterval = "skipForwardInterval"
    static let skipBackwardInterval = "skipBackwardInterval"
    static let fullScreenDetailsHintSeen = "fullScreenDetailsHintSeen"
    static let syncSubscribedPodcastsToWatch = "syncSubscribedPodcastsToWatch"
    static let watchMaxSyncSpaceMB = "watchMaxSyncSpaceMB"
    static let resumeRewindEnabled = "resumeRewindEnabled"
    static let resumeRewindThreshold = "resumeRewindThreshold"
    static let resumeRewindAmount = "resumeRewindAmount"
    static let accentColor = "accentColor"
    static let playlistAutoAdvanceEnabled = "playlistAutoAdvanceEnabled"
    static let watchPlaylistSyncLimit = "watchPlaylistSyncLimit"
    static let icloudBackupEnabled = "icloudBackupEnabled"
    static let icloudBackupLastSuccessAt = "icloudBackupLastSuccessAt"
    static let icloudBackupLastAttemptAt = "icloudBackupLastAttemptAt"
    static let icloudBackupLastErrorMessage = "icloudBackupLastErrorMessage"
}

/// How many episodes of a "Sync to Watch" playlist the phone keeps ready on the
/// Watch. Governs the auto-download readiness set, the transfer queue, and the
/// authoritative library list sent to the Watch so all three stay in agreement.
enum WatchPlaylistSyncLimit: String, CaseIterable, Identifiable {
    case tenUnplayed
    case twentyFiveUnplayed
    case fiftyUnplayed
    case hundredUnplayed
    case allUnplayed
    case all

    var id: String { rawValue }

    static let `default`: WatchPlaylistSyncLimit = .fiftyUnplayed

    var displayName: String {
        switch self {
        case .tenUnplayed: return "10 unplayed"
        case .twentyFiveUnplayed: return "25 unplayed"
        case .fiftyUnplayed: return "50 unplayed"
        case .hundredUnplayed: return "100 unplayed"
        case .allUnplayed: return "All unplayed"
        case .all: return "All episodes"
        }
    }

    /// Maximum episodes to sync per playlist; `nil` means unlimited.
    var maxEpisodes: Int? {
        switch self {
        case .tenUnplayed: return 10
        case .twentyFiveUnplayed: return 25
        case .fiftyUnplayed: return 50
        case .hundredUnplayed: return 100
        case .allUnplayed, .all: return nil
        }
    }

    /// Whether already-played episodes are included in the synced set.
    var includesPlayed: Bool { self == .all }
}

/// Supported presentation themes for the app.
enum AppTheme: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system:
            return "Match System"
        case .light:
            return "Light"
        case .dark:
            return "Dark"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system:
            return nil
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }
}

enum AccentColorOption: String, CaseIterable, Identifiable {
    case nativeBlue
    case martianOrange
    case cobaltBlue
    case emerald
    case amethyst
    case crimson
    case teal

    static let `default`: AccentColorOption = .nativeBlue

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .nativeBlue: return "Blue"
        case .martianOrange: return "Martian Orange"
        case .cobaltBlue: return "Cobalt Blue"
        case .emerald: return "Emerald"
        case .amethyst: return "Amethyst"
        case .crimson: return "Crimson"
        case .teal: return "Teal"
        }
    }

    var color: Color { Color(uiColor) }

    private static let nativeBlueUIColor: UIColor = {
        #if os(watchOS)
        return UIColor(red: 142 / 255, green: 178 / 255, blue: 1, alpha: 1)
        #else
        return UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 142 / 255, green: 178 / 255, blue: 1, alpha: 1)
                : UIColor(red: 36 / 255, green: 89 / 255, blue: 196 / 255, alpha: 1)
        }
        #endif
    }()

    var uiColor: UIColor {
        switch self {
        case .nativeBlue: return Self.nativeBlueUIColor
        case .martianOrange: return UIColor(red: 1.0, green: 69 / 255, blue: 0, alpha: 1.0)
        case .cobaltBlue: return UIColor(red: 10 / 255, green: 132 / 255, blue: 1.0, alpha: 1.0)
        case .emerald: return UIColor(red: 48 / 255, green: 209 / 255, blue: 88 / 255, alpha: 1.0)
        case .amethyst: return UIColor(red: 191 / 255, green: 90 / 255, blue: 242 / 255, alpha: 1.0)
        case .crimson: return UIColor(red: 1.0, green: 55 / 255, blue: 95 / 255, alpha: 1.0)
        case .teal: return UIColor(red: 46 / 255, green: 196 / 255, blue: 212 / 255, alpha: 1.0)
        }
    }
}

/// Convenience helpers for reading and writing preference values with sensible fallbacks.
struct AppPreferences {
    private static let defaultSkipForward: TimeInterval = 15
    private static let defaultSkipBackward: TimeInterval = 15
    static let defaultWatchMaxSyncSpaceMB: Int = 4096
    static let defaultResumeRewindThreshold: TimeInterval = 300.0  // 5 minutes
    static let defaultResumeRewindAmount: TimeInterval = 10.0      // 10 seconds
    static let minWatchMaxSyncSpaceMB: Int = 512
    static let maxWatchMaxSyncSpaceMB: Int = 65536

    static func skipForwardInterval(using defaults: UserDefaults = .standard) -> TimeInterval {
        let value = defaults.double(forKey: AppPreferenceKey.skipForwardInterval)
        return value > 0 ? value : defaultSkipForward
    }

    static func skipBackwardInterval(using defaults: UserDefaults = .standard) -> TimeInterval {
        let value = defaults.double(forKey: AppPreferenceKey.skipBackwardInterval)
        return value > 0 ? value : defaultSkipBackward
    }

    static func setSkipForwardInterval(_ interval: TimeInterval, defaults: UserDefaults = .standard) {
        defaults.set(interval, forKey: AppPreferenceKey.skipForwardInterval)
    }

    static func setSkipBackwardInterval(_ interval: TimeInterval, defaults: UserDefaults = .standard) {
        defaults.set(interval, forKey: AppPreferenceKey.skipBackwardInterval)
    }

    static func watchMaxSyncSpaceMB(using defaults: UserDefaults = .standard) -> Int {
        let value = defaults.integer(forKey: AppPreferenceKey.watchMaxSyncSpaceMB)
        return sanitizeWatchMaxSyncSpaceMB(value)
    }

    static func setWatchMaxSyncSpaceMB(_ mb: Int, defaults: UserDefaults = .standard) {
        defaults.set(sanitizeWatchMaxSyncSpaceMB(mb), forKey: AppPreferenceKey.watchMaxSyncSpaceMB)
    }

    static func sanitizeWatchMaxSyncSpaceMB(_ mb: Int) -> Int {
        if mb <= 0 { return defaultWatchMaxSyncSpaceMB }
        return min(max(mb, minWatchMaxSyncSpaceMB), maxWatchMaxSyncSpaceMB)
    }

    // MARK: - Resume Rewind

    static func resumeRewindEnabled(using defaults: UserDefaults = .standard) -> Bool {
        // Default true — key absent means feature is on
        if defaults.object(forKey: AppPreferenceKey.resumeRewindEnabled) == nil { return true }
        return defaults.bool(forKey: AppPreferenceKey.resumeRewindEnabled)
    }

    static func setResumeRewindEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: AppPreferenceKey.resumeRewindEnabled)
    }

    static func resumeRewindThreshold(using defaults: UserDefaults = .standard) -> TimeInterval {
        let value = defaults.double(forKey: AppPreferenceKey.resumeRewindThreshold)
        return value > 0 ? value : defaultResumeRewindThreshold
    }

    static func setResumeRewindThreshold(_ seconds: TimeInterval, defaults: UserDefaults = .standard) {
        defaults.set(seconds, forKey: AppPreferenceKey.resumeRewindThreshold)
    }

    static func resumeRewindAmount(using defaults: UserDefaults = .standard) -> TimeInterval {
        let value = defaults.double(forKey: AppPreferenceKey.resumeRewindAmount)
        return value > 0 ? value : defaultResumeRewindAmount
    }

    static func setResumeRewindAmount(_ seconds: TimeInterval, defaults: UserDefaults = .standard) {
        defaults.set(seconds, forKey: AppPreferenceKey.resumeRewindAmount)
    }

    // MARK: - Playlist Auto-Advance

    static func playlistAutoAdvanceEnabled(using defaults: UserDefaults = .standard) -> Bool {
        // Default false — key absent means auto-advance is off
        if defaults.object(forKey: AppPreferenceKey.playlistAutoAdvanceEnabled) == nil { return false }
        return defaults.bool(forKey: AppPreferenceKey.playlistAutoAdvanceEnabled)
    }

    static func setPlaylistAutoAdvanceEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: AppPreferenceKey.playlistAutoAdvanceEnabled)
    }

    // MARK: - Watch Playlist Sync Limit

    static func watchPlaylistSyncLimit(using defaults: UserDefaults = .standard) -> WatchPlaylistSyncLimit {
        guard let raw = defaults.string(forKey: AppPreferenceKey.watchPlaylistSyncLimit),
              let value = WatchPlaylistSyncLimit(rawValue: raw) else {
            return .default
        }
        return value
    }

    static func setWatchPlaylistSyncLimit(_ limit: WatchPlaylistSyncLimit, defaults: UserDefaults = .standard) {
        defaults.set(limit.rawValue, forKey: AppPreferenceKey.watchPlaylistSyncLimit)
    }
}
