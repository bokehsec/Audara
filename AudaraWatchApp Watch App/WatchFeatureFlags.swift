//
//  WatchFeatureFlags.swift
//  AudaraWatchApp Watch App
//

import Foundation

enum WatchFeatureFlags {
    /// Diagnostics menu and automatic log capture on Watch. On for all builds, including
    /// TestFlight, while Audara is in testing. Keep in step with `FeatureFlags.diagnosticsEnabled`.
    static let diagnosticsEnabled = true
}
