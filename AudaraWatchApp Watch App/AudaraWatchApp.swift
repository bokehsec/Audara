import SwiftUI
import WatchKit
import WatchConnectivity
import Foundation

private enum WatchStartupPreferencesSanitizer {
    static func sanitizeIfNeeded() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }

        let fileManager = FileManager.default
        guard let libraryURL = fileManager.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        let prefsURL = libraryURL
            .appendingPathComponent("Preferences", isDirectory: true)
            .appendingPathComponent("\(bundleID).plist")

        guard let data = try? Data(contentsOf: prefsURL) else { return }

        var format = PropertyListSerialization.PropertyListFormat.binary
        guard var plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: &format) as? [String: Any] else {
            return
        }

        let migrationKey = "watch_episode_artwork_file_migration_v1_completed"
        if plist[migrationKey] as? Bool == true {
            return
        }

        let docsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let artworkDirectoryURL = docsURL.appendingPathComponent("EpisodeArtwork", isDirectory: true)
        try? fileManager.createDirectory(at: artworkDirectoryURL, withIntermediateDirectories: true)

        var updated = false

        for key in plist.keys where key.hasPrefix("local_episode_meta_") {
            guard var meta = plist[key] as? [String: Any] else { continue }
            let idString = String(key.dropFirst("local_episode_meta_".count))

            if let artworkData = extractArtworkData(from: meta) {
                let artworkURL = artworkDirectoryURL.appendingPathComponent(idString).appendingPathExtension("bin")
                if (try? artworkData.write(to: artworkURL, options: .atomic)) != nil {
                    updated = true
                }
            }

            let removedArtworkData = meta.removeValue(forKey: "artworkData") != nil
            let removedArtwork = meta.removeValue(forKey: "artwork") != nil
            if removedArtworkData || removedArtwork {
                plist[key] = meta
                updated = true
            }
        }

        guard updated else { return }

        plist[migrationKey] = true

        guard let sanitizedData = try? PropertyListSerialization.data(fromPropertyList: plist, format: format, options: 0) else {
            return
        }

        try? sanitizedData.write(to: prefsURL, options: .atomic)
        #if DEBUG
        print("⌚ [STARTUP] Sanitized oversized watch preferences before UserDefaults write")
        #endif
    }

    private static func extractArtworkData(from metadata: [String: Any]) -> Data? {
        if let data = metadata["artworkData"] as? Data, !data.isEmpty {
            return data
        }
        if let base64 = metadata["artworkData"] as? String,
           let data = Data(base64Encoded: base64),
           !data.isEmpty {
            return data
        }
        if let data = metadata["artwork"] as? Data, !data.isEmpty {
            return data
        }
        if let base64 = metadata["artwork"] as? String,
           let data = Data(base64Encoded: base64),
           !data.isEmpty {
            return data
        }
        return nil
    }
}

@main
struct AudaraWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) var appDelegate
    @AppStorage(AppPreferenceKey.accentColor) private var accentColorRaw: String = AccentColorOption.default.rawValue

    init() {
        // Register config defaults for observability/flags
        WatchConfig.registerDefaultsIfNeeded()
        DiagnosticLogStore.shared.enableCaptureByDefaultIfNeeded()
        // Defer heavy plist I/O off the main thread — the sanitizer is idempotent
        // and only needs to run once. It reads/writes the entire preferences plist
        // synchronously, which can block the first frame render by multiple seconds.
        Task { @MainActor in
            WatchStartupPreferencesSanitizer.sanitizeIfNeeded()
        }
        // Do NOT call WatchAppDelegate manually here — the @WKApplicationDelegateAdaptor
        // installs the delegate and the system calls applicationDidFinishLaunching()
        // on it once the app is fully launched. Calling it from init() runs before
        // any delegate is registered, so WKApplication APIs (scheduleBackgroundRefresh,
        // etc.) crash with "WKApplicationDelegate (null)".
    }

    var body: some Scene {
        WindowGroup {
            WatchContentView()
                .tint(resolvedAccent)
                .environment(\.appAccent, resolvedAccent)
        }
    }

    private var resolvedAccent: Color {
        AccentColorOption(rawValue: accentColorRaw)?.color ?? AccentColorOption.default.color
    }
}

class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() {
        Log.info("🚀 WatchAppDelegate initialized (WCSession handling moved to WatchViewModel)")
        // WCSession setup is now handled by WatchViewModel in WatchContentView.onAppear
        // This eliminates the delegate conflict
        scheduleNextBackgroundRefresh()
    }

    func applicationDidEnterBackground() {
        // Push the current local-playback position to the phone before suspension —
        // otherwise up to 15 s of listening vanishes if the app is killed while
        // backgrounded (P2).
        WatchAudioManager.shared.flushPositionNow(reason: "appDidEnterBackground")
    }

    // MARK: - Background Task Handling

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            switch task {
            case let task as WKApplicationRefreshBackgroundTask:
                handleApplicationRefresh(task)
            case let task as WKWatchConnectivityRefreshBackgroundTask:
                handleWatchConnectivityRefresh(task)
            default:
                task.setTaskCompletedWithSnapshot(false)
            }
        }
    }

    private func handleApplicationRefresh(_ task: WKApplicationRefreshBackgroundTask) {
        Log.info("⌚ BG-REFRESH: Application refresh task started")

        // Flush any pending confirmations that accumulated while suspended.
        // WatchViewModel is created by WatchContentView as a @StateObject, so we
        // access WCSession directly here for the lightweight flush path.
        if WCSession.isSupported() {
            let session = WCSession.default
            if session.activationState == .activated {
                // Flush pending confirmations from UserDefaults
                flushPendingConfirmationsToSession(session)
            }
        }

        // Schedule the next background refresh (~15 min from now)
        scheduleNextBackgroundRefresh()

        Log.info("⌚ BG-REFRESH: Application refresh task complete")
        task.setTaskCompletedWithSnapshot(false)
    }

    private func handleWatchConnectivityRefresh(_ task: WKWatchConnectivityRefreshBackgroundTask) {
        Log.info("⌚ BG-REFRESH: Watch Connectivity refresh task started")

        // WCSession has pending data (received files, user info, or application context).
        // The existing WCSessionDelegate callbacks in WatchViewModel+Transfers.swift
        // will fire automatically when the session's delegate is set and the run loop
        // processes the pending content. We just need to ensure the session is active
        // and let the existing pipeline drain.
        if WCSession.isSupported() {
            let session = WCSession.default
            if session.activationState == .activated {
                // Flush pending confirmations while we're awake
                flushPendingConfirmationsToSession(session)
            }
            // hasContentPending will keep delivering tasks until all content is drained
            if session.hasContentPending {
                Log.info("⌚ BG-REFRESH: WCSession has pending content, existing delegate pipeline will process")
            }
        }

        // Schedule next background refresh to keep the cycle going
        scheduleNextBackgroundRefresh()

        Log.info("⌚ BG-REFRESH: Watch Connectivity refresh task complete")
        task.setTaskCompletedWithSnapshot(false)
    }

    // MARK: - Background Refresh Scheduling

    func scheduleNextBackgroundRefresh() {
        let preferredDate = Date(timeIntervalSinceNow: 15 * 60) // 15 minutes
        WKApplication.shared().scheduleBackgroundRefresh(
            withPreferredDate: preferredDate,
            userInfo: nil
        ) { error in
            if let error = error {
                Log.error("⌚ BG-REFRESH: Failed to schedule: \(error.localizedDescription)")
            } else {
                Log.info("⌚ BG-REFRESH: Scheduled next refresh at \(preferredDate)")
            }
        }
    }

    // MARK: - Pending Confirmations Flush

    /// Flush pending confirmation messages from UserDefaults via transferUserInfo.
    /// This is the lightweight path used when WatchViewModel isn't available
    /// (background wake where the SwiftUI view hierarchy hasn't loaded).
    private func flushPendingConfirmationsToSession(_ session: WCSession) {
        let pendingConfirmationsKey = "watch_pending_confirmations"
        guard var queue = UserDefaults.standard.array(forKey: pendingConfirmationsKey) as? [[String: Any]],
              !queue.isEmpty else { return }

        Log.info("⌚ BG-REFRESH: Flushing \(queue.count) pending confirmations via transferUserInfo")
        while !queue.isEmpty {
            let msg = queue.removeFirst()
            _ = session.transferUserInfo(msg)
        }
        UserDefaults.standard.removeObject(forKey: pendingConfirmationsKey)
    }

}
