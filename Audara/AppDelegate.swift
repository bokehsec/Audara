//
//  AppDelegate.swift
//  Audara
//
//  Created on 2025-12-30.
//  TASK-501: Background Download Handler
//
//  Handles background URLSession events for podcast downloads
//

import UIKit
import SwiftUI
import OSLog
import BackgroundTasks

private final class BackgroundTaskCompletionState {
    private let lock = NSLock()
    private var _isCompleted = false

    var isCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCompleted
    }

    func complete(_ action: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !_isCompleted else { return }
        _isCompleted = true
        action()
    }
}

enum BackgroundRefreshDiagnostics {
    static let prefix = "com.audara.backgroundFeedRefresh."

    static let lastRegistrationAt = prefix + "lastRegistrationAt"
    static let lastRegistrationSucceeded = prefix + "lastRegistrationSucceeded"
    static let lastSubmissionAt = prefix + "lastSubmissionAt"
    static let lastSubmissionSucceeded = prefix + "lastSubmissionSucceeded"
    static let lastSubmissionError = prefix + "lastSubmissionError"
    static let lastScheduledEarliestBeginDate = prefix + "lastScheduledEarliestBeginDate"
    static let lastStartedAt = prefix + "lastStartedAt"
    static let lastSkippedAt = prefix + "lastSkippedAt"
    static let lastCompletedAt = prefix + "lastCompletedAt"
    static let lastCompletedSuccessfully = prefix + "lastCompletedSuccessfully"
    static let lastSummary = prefix + "lastSummary"
    static let backgroundRefreshStatus = prefix + "backgroundRefreshStatus"

    static func recordBackgroundRefreshStatus(_ status: UIBackgroundRefreshStatus) {
        UserDefaults.standard.set(status.description, forKey: backgroundRefreshStatus)
    }

    static func recordRegistration(succeeded: Bool) {
        UserDefaults.standard.set(Date(), forKey: lastRegistrationAt)
        UserDefaults.standard.set(succeeded, forKey: lastRegistrationSucceeded)
    }

    static func recordSubmission(earliestBeginDate: Date?, error: Error? = nil) {
        UserDefaults.standard.set(Date(), forKey: lastSubmissionAt)
        UserDefaults.standard.set(error == nil, forKey: lastSubmissionSucceeded)
        UserDefaults.standard.set(earliestBeginDate, forKey: lastScheduledEarliestBeginDate)
        if let error {
            UserDefaults.standard.set(error.localizedDescription, forKey: lastSubmissionError)
        } else {
            UserDefaults.standard.removeObject(forKey: lastSubmissionError)
        }
    }

    static func recordStarted() {
        UserDefaults.standard.set(Date(), forKey: lastStartedAt)
    }

    static func recordSkipped() {
        UserDefaults.standard.set(Date(), forKey: lastSkippedAt)
    }

    static func recordCompleted(summary: RefreshSummary) {
        UserDefaults.standard.set(Date(), forKey: lastCompletedAt)
        UserDefaults.standard.set(summary.wasSuccessful, forKey: lastCompletedSuccessfully)
        UserDefaults.standard.set(
            "\(summary.successfulFeeds) ok, \(summary.failedFeeds) failed, \(summary.totalNewEpisodes) new",
            forKey: lastSummary
        )
    }
}

private extension UIBackgroundRefreshStatus {
    var description: String {
        switch self {
        case .available:
            return "available"
        case .denied:
            return "denied"
        case .restricted:
            return "restricted"
        @unknown default:
            return "unknown"
        }
    }
}

enum AudaraTabBarAppearance {
    static func make(accent: UIColor = UIColor(red: 1.0, green: 69 / 255, blue: 0, alpha: 1.0)) -> UITabBarAppearance {
        let appearance = UITabBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.backgroundEffect = nil
        appearance.backgroundColor = UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return UIColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
            }
            return .systemBackground
        }

        let itemAppearances = [
            appearance.stackedLayoutAppearance,
            appearance.inlineLayoutAppearance,
            appearance.compactInlineLayoutAppearance
        ]
        itemAppearances.forEach { itemAppearance in
            itemAppearance.normal.iconColor = .secondaryLabel
            itemAppearance.normal.titleTextAttributes = [.foregroundColor: UIColor.secondaryLabel]
            itemAppearance.selected.iconColor = accent
            itemAppearance.selected.titleTextAttributes = [.foregroundColor: accent]
        }

        return appearance
    }

    static func apply(accent: UIColor) {
        let appearance = make(accent: accent)
        // Update the proxy so future tab bars get the right appearance
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
        // Update every live UITabBar already on screen (proxy doesn't retroactively apply)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                updateTabBars(in: window, appearance: appearance)
            }
        }
    }

    private static func updateTabBars(in view: UIView, appearance: UITabBarAppearance) {
        if let tabBar = view as? UITabBar {
            tabBar.standardAppearance = appearance
            tabBar.scrollEdgeAppearance = appearance
        }
        for subview in view.subviews {
            updateTabBars(in: subview, appearance: appearance)
        }
    }
}

class AppDelegate: NSObject, UIApplicationDelegate {

    private let logger = Logger(subsystem: "com.audara.app", category: "downloads")

    /// Handle background URLSession events
    /// Called by system when background downloads complete while app is suspended
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        logger.info("📥 Background URLSession event: \(identifier)")

        // Route to PodcastDownloadManager if it's our session
        if identifier == "com.audara.podcast.downloads" {
            logger.info("📥 Routing to PodcastDownloadManager")

            // Store completion handler - will be called when all downloads complete
            Task { @MainActor in
                PodcastDownloadManager.shared.backgroundCompletionHandler = completionHandler
            }
        } else if identifier == StorytellerDownloadManager.sessionIdentifier {
            StorytellerDownloadManager.shared.backgroundCompletionHandler = completionHandler
            StorytellerDownloadManager.shared.activate()
        } else {
            // Unknown session - call completion handler immediately
            logger.warning("📥 Unknown background session identifier: \(identifier)")
            completionHandler()
        }
    }

    /// App finished launching
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        logger.info("📱 AppDelegate: Application finished launching")

        // Note: Background URL session events are handled by handleEventsForBackgroundURLSession
        // No need to check launch options for session identifier

        DiagnosticLogStore.shared.enableCaptureByDefaultIfNeeded()
        // Unit-test host: never upload logs from a test run. Background-task
        // registration below stays, because code under test submits BG requests
        // and BGTaskScheduler asserts on submitting an unregistered identifier.
        if !AppRuntime.isUnitTestHost {
            RemoteLogs.startIfNeeded()
        }

        registerDefaults()
        configureTabBarAppearance()
        _ = NetworkMonitor.shared
        BackgroundRefreshDiagnostics.recordBackgroundRefreshStatus(application.backgroundRefreshStatus)
        registerBackgroundPrefetchTask()
        registerBackgroundFeedRefreshTask()
        registerBackgroundWatchSyncPumpTask()
        registerBackgroundICloudBackupTask()

        return true
    }

    // MARK: - Background Prefetch Task

    private let prefetchTaskIdentifier = "com.audara.podcast-prefetch"
    private let feedRefreshTaskIdentifier = "com.audara.feed-refresh"
    private static let watchSyncPumpTaskIdentifier = "com.audara.watch-sync-pump"

    private func registerBackgroundPrefetchTask() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: prefetchTaskIdentifier,
            using: nil
        ) { task in
            Task { @MainActor in
                await self.handleBackgroundPrefetch(task as! BGProcessingTask)
            }
        }
    }

    @MainActor
    private func handleBackgroundPrefetch(_ task: BGProcessingTask) async {
        logger.info("📥 Background prefetch task started")
        let completionState = BackgroundTaskCompletionState()

        task.expirationHandler = {
            completionState.complete {
                task.setTaskCompleted(success: false)
            }
        }

        await executeBackgroundPrefetchWorkflow(
            prefetch: {
                PodcastDownloadManager.shared.runRepeatablePrefetch(reason: "bg-task")
            },
            maintenance: {
                _ = await StorageService.shared.performPodcastStorageMaintenance(
                    container: PersistenceController.shared.container,
                    allowOrphanScan: true
                )
            },
            scheduleNext: {
                self.scheduleNextBackgroundPrefetch()
            },
            markComplete: { success in
                completionState.complete {
                    task.setTaskCompleted(success: success)
                }
            }
        )
    }

    @MainActor
    func executeBackgroundPrefetchWorkflow(
        prefetch: () -> Void,
        maintenance: @escaping () async -> Void,
        scheduleNext: () -> Void,
        markComplete: (Bool) -> Void
    ) async {
        prefetch()
        await maintenance()
        scheduleNext()
        // Watch transfer pumping deliberately lives only in the dedicated
        // watch-sync-pump task; this task is plugged-in deferrable maintenance (R6).
        markComplete(true)
    }

    func scheduleNextBackgroundPrefetch() {
        let request = BGProcessingTaskRequest(identifier: prefetchTaskIdentifier)
        request.requiresNetworkConnectivity = true
        // Deferrable maintenance: external power disables the CPU monitor and gives
        // this task minutes of runtime instead of competing with app-refresh budget (R6).
        request.requiresExternalPower = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 2 * 60 * 60)

        do {
            try BGTaskScheduler.shared.submit(request)
            logger.info("📥 Scheduled next background prefetch task")
        } catch {
            logger.error("📥 Failed to schedule background prefetch: \(error.localizedDescription)")
        }
    }

    // MARK: - Background Feed Refresh Task

    private func registerBackgroundFeedRefreshTask() {
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: feedRefreshTaskIdentifier,
            using: nil
        ) { task in
            Task { @MainActor in
                await self.handleBackgroundFeedRefresh(task as! BGAppRefreshTask)
            }
        }
        BackgroundRefreshDiagnostics.recordRegistration(succeeded: registered)
        logger.info("Background feed refresh registration succeeded=\(registered, privacy: .public)")
    }

    @MainActor
    private func handleBackgroundFeedRefresh(_ task: BGAppRefreshTask) async {
        logger.info("🔄 Background feed refresh task started")
        BackgroundRefreshDiagnostics.recordStarted()
        let completionState = BackgroundTaskCompletionState()

        task.expirationHandler = {
            completionState.complete {
                task.setTaskCompleted(success: false)
            }
        }

        let podcastService = PodcastService()
        await executeBackgroundFeedRefreshWorkflow(
            scheduleNext: {
                self.scheduleNextBackgroundFeedRefresh()
            },
            startRefreshIfAllowed: {
                await RefreshCoordinator.shared.startRefreshIfAllowed(
                    trigger: .backgroundRefresh,
                    force: false,
                    lastSuccess: podcastService.lastSuccessfulFullRefresh
                )
            },
            refreshAll: {
                await podcastService.refreshAll(
                    autoDownload: UserDefaults.standard.bool(forKey: "autoCacheEpisodes"),
                    trigger: .background
                )
            },
            finishRefresh: { token, success in
                await RefreshCoordinator.shared.finishRefresh(token, success: success)
            },
            runWatchWork: {
                if FeatureFlags.watchSyncEnabled {
                    await WatchSyncCoordinator.shared.runOneShotTransferPump(reason: "backgroundFeedRefresh")

                    // Drain loop: use remaining budget for watch sync
                    _ = await Self.runTransferDrainLoop(
                        reason: "bgFeedRefreshDrain",
                        budget: 20.0,
                        isExpired: { completionState.isCompleted }
                    )
                }
            },
            markComplete: { success in
                completionState.complete {
                    task.setTaskCompleted(success: success)
                }
            }
        )
    }

    @MainActor
    func executeBackgroundFeedRefreshWorkflow(
        scheduleNext: () -> Void,
        startRefreshIfAllowed: @escaping () async -> UUID?,
        refreshAll: @escaping () async -> RefreshSummary,
        finishRefresh: @escaping (UUID, Bool) async -> Void,
        runWatchWork: @escaping () async -> Void,
        markComplete: (Bool) -> Void
    ) async {
        scheduleNext()

        guard let token = await startRefreshIfAllowed() else {
            logger.info("🔄 Background feed refresh: skipped (cooldown or fresh)")
            BackgroundRefreshDiagnostics.recordSkipped()
            markComplete(true)
            return
        }

        let summary = await refreshAll()
        await finishRefresh(token, summary.wasSuccessful)
        BackgroundRefreshDiagnostics.recordCompleted(summary: summary)

        logger.info("🔄 Background feed refresh complete: \(summary.successfulFeeds) ok, \(summary.failedFeeds) failed, \(summary.totalNewEpisodes) new")

        await runWatchWork()

        markComplete(summary.wasSuccessful)
    }

    @MainActor
    func scheduleNextBackgroundFeedRefresh() {
        Self.scheduleNextFeedRefresh()
    }

    /// Pending watch-sync work means the next BG wake should be "as soon as iOS allows"
    /// rather than the 15-minute idle floor (R5). `earliestBeginDate` is only a hint;
    /// iOS still applies system-wide throttling.
    @MainActor
    private static var hasPendingWatchSyncWork: Bool {
        guard FeatureFlags.watchSyncEnabled else { return false }
        let coordinator = WatchSyncCoordinator.shared
        return coordinator.hasQueuedTransferWork || coordinator.hasOutstandingTransfers
    }

    @MainActor
    static func scheduleNextFeedRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: "com.audara.feed-refresh")
        let earliestBeginDate = hasPendingWatchSyncWork ? nil : Date(timeIntervalSinceNow: 15 * 60)
        request.earliestBeginDate = earliestBeginDate
        do {
            try BGTaskScheduler.shared.submit(request)
            BackgroundRefreshDiagnostics.recordSubmission(earliestBeginDate: earliestBeginDate)
        } catch {
            BackgroundRefreshDiagnostics.recordSubmission(earliestBeginDate: earliestBeginDate, error: error)
            Logger(subsystem: "com.audara.app", category: "refresh")
                .error("Failed to schedule feed refresh: \(error.localizedDescription)")
        }
    }

    // MARK: - Background Drain Loop

    private static let backgroundLogger = Logger(subsystem: "com.audara.app", category: "background")

    /// Run a drain loop that keeps the app alive within a BGTask window, re-priming
    /// the transfer pump as confirmations arrive and slots free up.
    /// Returns `true` if the loop completed normally, `false` if the budget expired.
    @MainActor
    static func runTransferDrainLoop(
        reason: String,
        budget: TimeInterval = 25.0,
        isExpired: () -> Bool
    ) async -> Bool {
        let logger = backgroundLogger
        let drainStart = Date()

        while !isExpired() {
            let elapsed = Date().timeIntervalSince(drainStart)
            guard elapsed < budget else {
                logger.info("⌚ Drain loop (\(reason)): budget exhausted (\(String(format: "%.1f", elapsed))s)")
                return false
            }

            let coordinator = WatchSyncCoordinator.shared
            let hasQueued = coordinator.hasQueuedTransferWork
            let hasOutstanding = coordinator.hasOutstandingTransfers

            guard hasQueued || hasOutstanding else {
                logger.info("⌚ Drain loop (\(reason)): queue drained, no remaining work")
                return true
            }

            // Brief sleep to allow confirmations to arrive and slots to free up
            try? await Task.sleep(for: .seconds(2))

            guard !isExpired() else { return false }

            // Re-prime the pump
            coordinator.requestTransferPump(reason: reason)
            // Give the pump a moment to run
            try? await Task.sleep(for: .seconds(3))

            logger.info("⌚ Drain loop (\(reason)): iteration (\(String(format: "%.1f", elapsed))s elapsed, queued=\(hasQueued), outstanding=\(hasOutstanding))")
        }

        return false
    }

    /// Spend the ~30-second grace window iOS grants on scene-background to drain
    /// queued watch transfers instead of surrendering it (R4). The expiration
    /// handler is the safety net; the drain loop ends the task when work is done.
    @MainActor
    static func flushWatchSyncOnSceneBackground() {
        guard hasPendingWatchSyncWork else { return }

        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "watchSyncFlush") {
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
                backgroundTaskID = .invalid
            }
        }
        guard backgroundTaskID != .invalid else { return }

        Task { @MainActor in
            await WatchSyncCoordinator.shared.runOneShotTransferPump(reason: "sceneResignActive")
            _ = await runTransferDrainLoop(
                reason: "sceneBackgroundFlush",
                budget: 20.0,
                isExpired: { backgroundTaskID == .invalid }
            )
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
                backgroundTaskID = .invalid
            }
        }
    }

    // MARK: - Background Watch Sync Pump Task

    private func registerBackgroundWatchSyncPumpTask() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.watchSyncPumpTaskIdentifier,
            using: nil
        ) { task in
            Task { @MainActor in
                await self.handleBackgroundWatchSyncPump(task as! BGProcessingTask)
            }
        }
    }

    @MainActor
    private func handleBackgroundWatchSyncPump(_ task: BGProcessingTask) async {
        logger.info("⌚ Background watch sync pump task started")
        let completionState = BackgroundTaskCompletionState()

        task.expirationHandler = {
            completionState.complete {
                task.setTaskCompleted(success: false)
            }
        }

        Self.scheduleNextWatchSyncPump()

        // Gate on whether there's any sync work at all, not the podcast-sync preference — this
        // pump also drives audiobook segment transfers, stuck-recovery, and queue refill, so an
        // audiobook-only user (podcast toggle off) still needs it to run (H5).
        let coordinator = WatchSyncCoordinator.shared
        let hasSyncWork = await coordinator.hasQueuedTransferWork
            || coordinator.hasOutstandingTransfers
            || coordinator.hasAnySyncMarkedContent
        guard FeatureFlags.watchSyncEnabled, hasSyncWork else {
            logger.info("⌚ Background watch sync pump: skipped (sync disabled or no sync work pending)")
            completionState.complete {
                task.setTaskCompleted(success: true)
            }
            return
        }

        await WatchSyncCoordinator.shared.ensurePreferredEpisodeSyncsAreQueued()

        // Initial pump pass
        await WatchSyncCoordinator.shared.runOneShotTransferPump(reason: "backgroundWatchSyncPump")

        // Drain loop: BGProcessingTask provides several minutes of runtime, so use a
        // larger budget than the old BGAppRefreshTask allowed.
        _ = await Self.runTransferDrainLoop(
            reason: "bgWatchSyncDrain",
            budget: 90.0,
            isExpired: { completionState.isCompleted }
        )

        logger.info("⌚ Background watch sync pump complete")
        completionState.complete {
            task.setTaskCompleted(success: true)
        }
    }

    @MainActor
    static func scheduleNextWatchSyncPump() {
        let request = BGProcessingTaskRequest(identifier: watchSyncPumpTaskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        request.earliestBeginDate = hasPendingWatchSyncWork ? nil : Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Logger(subsystem: "com.audara.app", category: "sync")
                .error("Failed to schedule watch sync pump: \(error.localizedDescription)")
        }
    }

    // MARK: - iCloud Backup Task

    private static let icloudBackupTaskIdentifier = "com.audara.icloud-backup"

    /// Minimum spacing between automatic backups. Product decision: daily.
    private static let icloudBackupInterval: TimeInterval = 24 * 60 * 60

    private func registerBackgroundICloudBackupTask() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.icloudBackupTaskIdentifier,
            using: nil
        ) { task in
            Task { @MainActor in
                await self.handleBackgroundICloudBackup(task as! BGProcessingTask)
            }
        }
    }

    @MainActor
    private func handleBackgroundICloudBackup(_ task: BGProcessingTask) async {
        let completionState = BackgroundTaskCompletionState()

        task.expirationHandler = {
            completionState.complete {
                task.setTaskCompleted(success: false)
            }
        }

        let succeeded = await Self.runICloudBackupIfDue(reason: "bg-task")

        // Always reschedule, success or not — a failed backup should retry
        // tomorrow rather than silently ending the chain.
        Self.scheduleNextICloudBackup()

        completionState.complete {
            task.setTaskCompleted(success: succeeded)
        }
    }

    /// Runs a backup when enabled and the interval has elapsed.
    ///
    /// Returns true when a backup was written or was legitimately skipped;
    /// false only on a real failure. Shared by the BGTask and the
    /// opportunistic on-background trigger, since BGTask delivery is never
    /// guaranteed and the two must not double-run.
    @MainActor
    @discardableResult
    static func runICloudBackupIfDue(reason: String) async -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: AppPreferenceKey.icloudBackupEnabled) else { return true }

        let lastSuccess = defaults.double(forKey: AppPreferenceKey.icloudBackupLastSuccessAt)
        let elapsed = Date().timeIntervalSince1970 - lastSuccess
        guard lastSuccess == 0 || elapsed >= icloudBackupInterval else { return true }

        let logger = Logger(subsystem: "com.audara.app", category: "icloud-backup")
        do {
            let manifest = try await ICloudBackupService.performBackup()
            defaults.set(manifest.createdAt.timeIntervalSince1970, forKey: AppPreferenceKey.icloudBackupLastSuccessAt)
            defaults.removeObject(forKey: AppPreferenceKey.icloudBackupLastErrorMessage)
            logger.info("Backup succeeded (\(reason, privacy: .public))")
            return true
        } catch {
            defaults.set(error.localizedDescription, forKey: AppPreferenceKey.icloudBackupLastErrorMessage)
            logger.error("Backup failed (\(reason, privacy: .public)): \(error.localizedDescription)")
            return false
        }
    }

    @MainActor
    static func scheduleNextICloudBackup() {
        let request = BGProcessingTaskRequest(identifier: icloudBackupTaskIdentifier)
        request.requiresNetworkConnectivity = true
        // Deferrable maintenance, matching the prefetch task's rationale:
        // external power disables the CPU monitor and buys real runtime.
        request.requiresExternalPower = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: icloudBackupInterval)

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Logger(subsystem: "com.audara.app", category: "icloud-backup")
                .error("Failed to schedule backup task: \(error.localizedDescription)")
        }
    }

    // MARK: - Defaults Registration

    private func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            "autoCacheEpisodes": true,
            "maxStorageMB": 10_000,  // 10 GB — prevents unbounded podcast storage growth
            "autoDownloadNewEpisodes": false,
            "autoDownloadKeepLatestCount": 3,
            "autoDownloadMaxPerSession": 3,
            "autoDownloadNewEpisodesSeeded": false,
            "downloadOnCellular": false,
            AppPreferenceKey.watchMaxSyncSpaceMB: AppPreferences.defaultWatchMaxSyncSpaceMB
        ])
    }

    // MARK: - One-Time UI Configuration

    private func configureTabBarAppearance() {
        let raw = UserDefaults.standard.string(forKey: AppPreferenceKey.accentColor) ?? ""
        let accent = (AccentColorOption(rawValue: raw) ?? .default).uiColor
        AudaraTabBarAppearance.apply(accent: accent)
        UITableView.appearance().sectionHeaderTopPadding = 0
    }
}
