import Foundation

// Simplified configuration for Watch playback
struct WatchConfig {
    // Keys for any future configuration needs
    private static let kMemoryGuardEnabled = "watch_memory_guard_enabled"
    private static let kMemoryGuardMB = "watch_memory_guard_mb"

    private static let defaultMemoryGuardEnabled = true
    private static let defaultMemoryGuardMB = 120

    // Defaults - minimal configuration needed
    private static let defaults: [String: Any] = [
        kMemoryGuardEnabled: defaultMemoryGuardEnabled,
        kMemoryGuardMB: defaultMemoryGuardMB
    ]

    // Ensure defaults are registered once
    static func registerDefaultsIfNeeded() {
        UserDefaults.standard.register(defaults: defaults)
    }

    // Accessors - only keep what's actually used
    static var memoryGuardEnabled: Bool {
        UserDefaults.standard.object(forKey: kMemoryGuardEnabled) as? Bool ?? defaultMemoryGuardEnabled
    }
    static var memoryGuardMB: Int {
        UserDefaults.standard.object(forKey: kMemoryGuardMB) as? Int ?? defaultMemoryGuardMB
    }
}
