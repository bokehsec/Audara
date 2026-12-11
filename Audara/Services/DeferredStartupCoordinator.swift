import UIKit
import Foundation
import OSLog

/// Coordinates deferred execution of heavy startup tasks after app is interactive
/// Uses event-based triggering (scene phase .active) instead of time-based delays
@MainActor
class DeferredStartupCoordinator: ObservableObject {
    static let shared = DeferredStartupCoordinator()

    // Execution state tracking
    private var hasExecutedStartupTasks = false
    private var isExecuting = false

    private let logger = Logger(subsystem: "com.audara.app", category: "startup")

    private init() {
        logger.info("🚀 DeferredStartupCoordinator initialized")
    }

    /// Perform all deferred startup tasks
    /// Called once when app becomes active for the first time
    /// Uses priority-based execution (high priority tasks first, then low priority after delay)
    func performDeferredStartup() async {
        // Guard against duplicate execution
        guard !hasExecutedStartupTasks else {
            logger.info("⏭️ Startup tasks already executed, skipping")
            return
        }

        guard !isExecuting else {
            logger.info("⏭️ Startup tasks currently executing, skipping")
            return
        }

        isExecuting = true
        logger.info("🚀 Starting deferred startup tasks")

        let startTime = Date()

        // Give the UI a short grace window before any heavy startup work.
        try? await Task.sleep(for: .seconds(1))

        // High-priority tasks (QoS.utility)
        await executeHighPriorityTasks()

        // Medium delay before low-priority tasks
        try? await Task.sleep(for: .seconds(3))

        // Low-priority tasks (QoS.background)
        await executeLowPriorityTasks()

        let duration = Date().timeIntervalSince(startTime)
        logger.info("✅ Deferred startup complete in \(String(format: "%.2f", duration))s")

        hasExecutedStartupTasks = true
        isExecuting = false
    }

    // MARK: - Task Execution

    private func executeHighPriorityTasks() async {
        logger.info("🔹 Executing high-priority tasks")

        // Task 1: One-time repair for mismatched episode file mappings
        let repairedCount = StorageService.shared.repairMismatchedEpisodePaths(
            context: PersistenceController.shared.container.viewContext
        )
        if repairedCount > 0 {
            logger.info("📥 Startup repair cleared \(repairedCount) mismatched episode path(s)")
        }

        // Task 2: Watch sync reconciliation (if Watch is available)
        await Task.detached(priority: .utility) {
            await WatchSyncCoordinator.shared.performDeferredStartup()
        }.value

        // Task 3: Recover interrupted watch segmentation preparations.
        await Task.detached(priority: .utility) {
            await WatchSyncCoordinator.shared.recoverInterruptedSegmentationPreparationsFromStartup()
        }.value

        // Task 4: Storyteller — fail interrupted imports cleanly and send queued Reading
        // statuses. Runs regardless of the feature flag so stored work is never stranded.
        StorytellerDownloadManager.shared.activate()
        StorytellerImportCoordinator.shared.reconcileAtLaunch()
        if StorytellerAccountStore.shared.isConnected {
            Task { await StorytellerProgressBridge.shared.deliverNow() }
        }

        // Task 5: PinePods — resume watching for play-state changes and reconcile with the
        // server. Without a linked account this does nothing and makes no network calls.
        if PinePodsAccountStore.shared.isConnected {
            Task { @MainActor in
                PinePodsSyncBridge.shared.activate()
                PinePodsSyncBridge.shared.foregroundSync(force: true)
            }
        }
    }

    private func executeLowPriorityTasks() async {
        if PerformanceLogger.shared.isPodcastStartupJourneyActive() {
            logger.info("⏸️ Delaying low-priority startup tasks until podcast startup settles")
            await PerformanceLogger.shared.waitForPodcastStartupJourneyToFinish()
        }

        logger.info("🔹 Executing low-priority tasks")

        // Task 1: Resume pending downloads
        await Task.detached(priority: .background) {
            await PodcastDownloadManager.shared.performDeferredStartup()
        }.value

        // Task 2: Reconcile protected readiness downloads (Continue Listening + On Deck)
        await Task.detached(priority: .background) {
            await MainActor.run {
                PodcastDownloadManager.shared.reconcileProtectedReadinessDownloads(reason: "startup")
            }
        }.value

        // Task 3: Auto-download new episodes (lower effective priority — queued after readiness)
        await Task.detached(priority: .background) {
            let maxDownloads = UserDefaults.standard.integer(forKey: "autoDownloadMaxPerSession")
            await MainActor.run {
                PodcastDownloadManager.shared.autoDownloadExistingNewEpisodes(
                    trigger: .startup,
                    maxDownloads: maxDownloads > 0 ? maxDownloads : nil
                )
            }
        }.value

        // Task 4: Deterministic startup storage maintenance.
        // Always runs soft-cap eviction at launch, while orphan scans remain on a longer cadence.
        await Task.detached(priority: .background) {
            _ = await StorageService.shared.performPodcastStorageMaintenance(
                container: PersistenceController.shared.container,
                bypassGeneralThrottle: true,
                allowOrphanScan: true
            )
        }.value

        // Task 5: Schedule a background prefetch task for proactive downloads
        // while the app is in the background (BGTaskScheduler).
        (UIApplication.shared.delegate as? AppDelegate)?.scheduleNextBackgroundPrefetch()

        // Task 6: Trim persistent history older than 7 days — history tracking is on
        // and has no consumer, so it accretes forever without this.
        await PersistenceController.shared.purgePersistentHistory()

        // Task 7: Backfill placeholder artwork for existing books with nil artwork.
        // One-time migration — becomes a no-op once all books have artwork.
        let backfilled = PlaceholderArtworkGenerator.backfillPlaceholderArtwork(
            in: PersistenceController.shared.container.viewContext
        )
        if backfilled > 0 {
            logger.info("🎨 Backfilled placeholder artwork for \(backfilled) audiobook(s)")
        }

        // Task 8: Swap placeholder art on Storyteller books for the server's cover.
        await StorytellerProgressBridge.shared.repairPlaceholderCovers()
    }

    /// Reset execution state (for testing only)
    func reset() {
        hasExecutedStartupTasks = false
        isExecuting = false
        logger.info("🔄 Startup coordinator reset")
    }
}
