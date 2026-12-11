import Foundation
import WatchConnectivity
@preconcurrency import CoreData
import Combine
import os
import UIKit

enum EpisodeWatchSyncPolicy {
    @discardableResult
    static func handleLocalFileUnavailable(
        for episode: Episode,
        clearLocalFileURL: Bool,
        updatedAt: Date = Date()
    ) -> Bool {
        var didChange = false

        if clearLocalFileURL, episode.localFileURL != nil {
            episode.localFileURL = nil
            didChange = true
        }

        guard let syncState = episode.watchSyncState else {
            return didChange
        }

        let currentState = syncState.state?.lowercased() ?? "idle"
        let targetState: String
        let targetProgress: Double

        if currentState == "removed" {
            targetState = "removed"
            targetProgress = 0.0
        } else if syncState.onWatch {
            targetState = "completed"
            targetProgress = 1.0
        } else {
            targetState = "idle"
            targetProgress = 0.0
        }

        if syncState.shouldSync {
            syncState.shouldSync = false
            didChange = true
        }

        if currentState != targetState {
            syncState.state = targetState
            didChange = true
        }

        if abs(syncState.progress - targetProgress) > 0.0001 {
            syncState.progress = targetProgress
            didChange = true
        }

        if syncState.onWatch && targetState != "completed" {
            syncState.onWatch = false
            didChange = true
        }

        if syncState.lastError != nil {
            syncState.lastError = nil
            didChange = true
        }

        if syncState.lastErrorCode != 0 {
            syncState.lastErrorCode = 0
            didChange = true
        }

        if syncState.lastTransferId != nil {
            syncState.lastTransferId = nil
            didChange = true
        }

        if didChange {
            syncState.updatedAt = updatedAt
        }

        return didChange
    }
}

/// Central orchestrator for Apple Watch audiobook sync operations
/// Manages sync state, progress tracking, and file transfers
/// @MainActor ensures all Core Data viewContext access is on the main thread
@MainActor
class WatchSyncCoordinator: NSObject, ObservableObject {
    enum TransferLane {
        case episode
        case segment
    }

    struct SegmentationRepairLease {
        let audiobookId: UUID
    }

    enum ParsedTransferKind {
        case episode
        case segment
        case audiobook
        case unknown
    }

    struct ParsedTransferMetadata {
        let kind: ParsedTransferKind
        let transferUUID: String?
        let audiobookId: UUID?
        let segmentId: UUID?
        let episodeId: UUID?
        let identityKey: String?
    }

    /// A fully-resolved completion target, produced after all fallback identity strategies
    /// have been applied. Callers must not read `WCSessionFileTransfer.file.metadata` for
    /// identity after this point — all identity is carried here.
    private struct ResolvedTransferIdentity {
        enum Source {
            case metadata       // fast path: metadata was present and complete
            case activeTransfer // same-session: matched via activeTransfers object identity + lastTransferId
            case fileURLEpisode // fallback: episode UUID parsed from callback fileURL filename
            case fileURLSegment // fallback: canonical path matched against active segment rows
        }
        let kind: ParsedTransferKind
        let source: Source
        let transferUUID: String?
        let episodeId: UUID?
        let segmentId: UUID?
        let audiobookId: UUID?
    }

    struct EffectiveTransferLoad {
        let localCount: Int
        let outstandingCount: Int
        let activeUnionCount: Int
    }
    // Verbose NSLog mirror toggle (UserDefaults or ENV)
    private static var verboseNSLogEnabled: Bool = {
        let env = ProcessInfo.processInfo.environment["VERBOSE_NSLOG"] == "1"
        let defaults = UserDefaults.standard.bool(forKey: "VerboseNSLog")
        return env || defaults
    }()
    private func slog(_ message: String) {
        if WatchSyncCoordinator.verboseNSLogEnabled {
            NSLog("[SYNC] %@", message)
        }
    }

    // MARK: - Migration Tracking

    /// UserDefaults key for tracking one-time iCloud migration completion
    private static let migrationCompletedKey = "com.audara.icloudMigrationCompleted_v1"

    /// Check if iCloud-to-local migration has already been completed
    private var hasCompletedMigration: Bool {
        get { UserDefaults.standard.bool(forKey: Self.migrationCompletedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.migrationCompletedKey) }
    }

    // Track current transfer ID to validate completion
    // Singleton - @MainActor class ensures all access is on main thread
    static let shared = WatchSyncCoordinator()
    
    // MARK: - Properties

    private var cancellables = Set<AnyCancellable>()

    /// Thread-safe cached reference to WCSession (captured on main thread during init)
    /// WCSession is thread-safe per Apple docs, so we can safely use this from any thread
    private let cachedSession: WCSession?

    /// Get the WCSession from WatchConnectivityManager (single source of truth)
    /// WCSession is thread-safe, so we can access it from any context
    /// Cached during init on main thread, safe to use from any thread
    var session: WCSession? {
        cachedSession  // Safe: immutable reference to thread-safe object
    }
    
    // Set to true when performDeferredStartup() is called before WCSession activation completes.
    // handleSessionActivation() checks this and re-runs the deferred startup if needed.
    private var deferredStartupSkippedDueToActivation = false

    // Re-entrancy guard for the reconnect-triggered sync-intent reconcile (A1). Collapses
    // overlapping runs so a reconnect arriving while a prior reconcile is still awaiting
    // segment prep doesn't stack a redundant Core Data scan. @MainActor serializes access.
    private var reconnectReconcileInFlight = false

    // Guards the reconnect-triggered Watch inventory verification so overlapping
    // reachability events don't stack duplicate inventory round-trips.
    private var inventoryVerifyInFlight = false
    /// Deferred reconnect work (inventory query + file pump); see handleReachabilityChange.
    private var reachableFollowUpTask: Task<Void, Never>?
    static let reachableFollowUpDelay: TimeInterval = 1.5

    // Performance monitoring
    var operationMetrics: [String: TimeInterval] = [:]
    
    // Queue management - parallel transfers with limit
    var activeTransfers: [String: WCSessionFileTransfer] = [:]  // transferId -> transfer
    var progressObservers: [String: NSKeyValueObservation] = [:]  // transferId -> observer
    private let maxConcurrentTransfers = 3  // Start conservative
    private let maxConcurrentEpisodeTransfers = 2  // Cap episode slots to prevent segment starvation

    // Reconciliation debouncing (prevent duplicate calls during app launch)
    private var lastReconciliationTime: TimeInterval = 0

    // Background/foreground tracking for orphan reconciliation
    private var lastBackgroundedTime: TimeInterval = 0

    // Durable awaiting-confirmation watchdog (single timeout mechanism).
    private var confirmationWatchdogTimer: Timer?
    private let confirmationWatchdogInterval: TimeInterval = 60.0
    private let confirmationTimeoutThreshold: TimeInterval = 600.0
    /// How long the Watch app must have been running after a delivery before a missing
    /// confirmation counts as a lost file. The Watch only receives delivered files while its
    /// app runs, so without this the watchdog re-sent the same episodes every 10 minutes for
    /// as long as the Watch app stayed closed (2026-10 telemetry: 2,056 sends for 336 episodes).
    nonisolated static let confirmationWatchContactGrace: TimeInterval = 120.0
    /// Last live sign that the Watch app is running: a message from it or it becoming reachable.
    /// Queued userInfo is not counted; it can arrive long after the Watch app stopped.
    private(set) var lastWatchAppContactAt: Date?

    private let deferredWatchDeleteDefaultsKey = "watchDeferredAudiobookDeletes_v1"
    private let defaultDeferredWatchDeleteDelay: TimeInterval = 8.0
    private var deferredWatchDeleteWorkItems: [UUID: DispatchWorkItem] = [:]

    // Progress throttling (per-transfer to prevent cross-transfer suppression)
    var lastProgressUpdate: [String: TimeInterval] = [:]  // Per-transfer timestamp tracking
    let progressUpdateThrottle: TimeInterval = 5.0  // Reduced from 1.0s - background sync doesn't need second-by-second updates
    var lastReportedProgress: [String: Double] = [:]  // Track last reported progress per transfer to avoid spam
    let progressReportThreshold: Double = 0.10  // Only report progress changes >= 10%

    // Periodic transfer health monitoring (mirrors Watch-side pattern in WatchViewModel)
    private var transferHealthTimer: Timer?
    private let transferHealthInterval: TimeInterval = 30.0
    private var outstandingProgressSnapshot: [String: Double] = [:]       // identityKey -> last observed fractionCompleted
    private var outstandingProgressSnapshotTime: [String: Date] = [:]     // identityKey -> time of last progress change
    private let staleTransferThreshold: TimeInterval = 600.0              // 10 min without progress = stale
    private var lastImmediateHealthCheckAt: Date = .distantPast
    private let immediateHealthCheckCooldown: TimeInterval = 15.0

    // Queue management and fairness
    private let staleEpisodeTransferThreshold: TimeInterval = 900.0       // 15 min in "transferring" → force reset to queued
    private let staleSegmentTransferThreshold: TimeInterval = 900.0       // 15 min in "transferring" → force reset to queued
    let maxQueuedEpisodes = 60                                     // Max episode queue depth (queued + transferring)
    private let maxEpisodeSlotsWhenSegmentsQueued = 2                      // Reserve ≥1 slot for segments when both lanes queued
    var watchAvailableStorageBytes: Int64?
    private var watchTotalStorageBytes: Int64?
    var watchStorageUpdatedAt: Date?

    private var watchFreeSpaceBackpressureThresholdBytes: Int64 {
        guard let total = watchTotalStorageBytes, total > 0 else {
            return 1024 * 1024 * 1024
        }
        return min(Int64(Double(total) * 0.1), 3221225472)
    }

    private enum WatchFileFailureReason {
        static let insufficientStorage = "insufficientStorage"
        static let insufficientStorageMessage = "Not enough watch storage. Free space, then sync this audiobook again from iPhone."
    }

    enum WatchSyncUserMessage {
        static let watchAppNotInstalled = "Install the Audara app on your Apple Watch, then try syncing again."
        static let fileAccessDenied = "This audio file isn't available locally on your iPhone. Download or re-import it, then try syncing again."
        static let episodeTooLarge = "This episode is over 1 GB, too large to copy to Apple Watch. Play it on iPhone instead."
    }

    /// Largest episode file sent to the Watch (1 GB). Bigger files (usually video podcasts) fill
    /// Watch storage and failed to transfer in 2026-10 telemetry (a 2.9 GB episode).
    nonisolated static let maxWatchEpisodeBytes: Int64 = 1_000_000_000
    /// App-defined `lastErrorCode` for an episode over `maxWatchEpisodeBytes` (not a WCError code).
    nonisolated static let episodeTooLargeErrorCode = 7100

    nonisolated static func isEpisodeTooLargeForWatch(fileSize: Int64) -> Bool {
        fileSize > maxWatchEpisodeBytes
    }

    // Lane-level failure circuit breakers
    private let circuitBreakerFailureThreshold = 5
    private let circuitBreakerAutoResetInterval: TimeInterval = 5 * 60  // 5 minutes
    var segmentFailureCount = 0
    var episodeFailureCount = 0
    var isSegmentCircuitBreakerTripped = false
    var isEpisodeCircuitBreakerTripped = false
    private var segmentCircuitBreakerTrippedAt: Date?
    private var episodeCircuitBreakerTrippedAt: Date?

    // Security-scoped resource tracking
    var activeSecurityScopedURLs: [UUID: (url: URL, hasAccess: Bool)] = [:]
    var segmentManifestFingerprints: [UUID: String] = [:]

    // Unified pump state (single-flight)
    private var isTransferPumpRunning = false
    private var transferPumpRequestedWhileRunning = false
    private var nextLanePreference: TransferLane = .episode
    private var lastServedSegmentAudiobookId: UUID?
    private var lastPumpSnapshotKey = ""

    // Segment preparation tracking (book-level, independent of segment state machine)
    var segmentationRepairInFlight: Set<UUID> = []
    private let segmentationRepairService = AudiobookSegmentationRepairService.shared
    private let segmentationRepairMarkerPrefix = "watchSegmentationRepairInProgress_"
    private let segmentationRepairStaleThreshold: TimeInterval = 900
    
    // Logging
    let logSync = Logger(subsystem: "com.audara.app", category: "sync")
    let logTiming = Logger(subsystem: "com.audara.app", category: "sync_timing")

    // MARK: - Local storage helpers (sandbox locations)

    private var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    // MARK: - Initialization

    override init() {
        // Check feature flag before initializing
        guard FeatureFlags.watchSyncEnabled else {
            self.cachedSession = nil
            super.init()
            logSync.info("📱 WatchSyncCoordinator: Watch sync disabled by feature flag")
            return
        }

        // Capture session during init
        // Access WCSession.default directly (thread-safe per Apple docs)
        // This is the same session WatchConnectivityManager uses
        self.cachedSession = WCSession.default

        super.init()
        logSync.info("📱 🏗️ COORDINATOR: WatchSyncCoordinator singleton initializing...")
        logSync.info("📱 📱 COORDINATOR: Current thread: \(Thread.current)")
        logSync.info("📱 📝 COORDINATOR: Logger initialized")

        logSync.info("📱 ✅ COORDINATOR: WatchSyncCoordinator singleton initialization complete")
        logSync.info("📱 ℹ️ COORDINATOR: Using WCSession from WatchConnectivityManager (single delegate)")
        logSync.info("📱 ⏱️ COORDINATOR: Deferred startup - reconciliation will run after UI ready")

        observePlaybackHistoryChanges()

        // reconcileState() moved to performDeferredStartup() - called after app is interactive
    }

    // MARK: - Deferred Startup

    /// Perform deferred startup tasks (called by DeferredStartupCoordinator)
    /// This method is called after the app UI is fully interactive, not during init
    /// Checks Watch availability before attempting reconciliation
    func performDeferredStartup() async {
        // Check feature flag first
        guard FeatureFlags.watchSyncEnabled else {
            logSync.info("📱 COORDINATOR: Watch sync disabled by feature flag, skipping deferred startup")
            return
        }

        logSync.info("📱 🚀 COORDINATOR: Starting deferred reconciliation")

        // Check if Watch is supported/installed
        guard WCSession.isSupported() else {
            logSync.info("📱 ⏭️ COORDINATOR: Watch not supported, skipping reconciliation")
            return
        }

        guard let session = session, session.isPaired else {
            logSync.info("📱 ⏭️ COORDINATOR: Watch not paired at startup (session may not be activated yet); will retry after activation")
            deferredStartupSkippedDueToActivation = true
            return
        }

        // MIGRATION: Move any iCloud files to local storage (one-time, prevents WCErrorCodeFileAccessDenied)
        await migrateICloudFilesToLocal()

        // STARTUP AUDIT: Cancel orphaned outstanding transfers from previous sessions.
        // Runs before reconciliation so stale slots are freed before the pump starts.
        let startupCancelled = cancelOrphanedOutstandingTransfers(reason: "startup")
        if startupCancelled > 0 {
            logSync.warning("🧹 STARTUP: Cancelled \(startupCancelled) orphaned outstanding transfer(s) from previous session")
        } else {
            let outstandingCount = session.outstandingFileTransfers.count
            logSync.info("🧹 STARTUP: Outstanding transfer audit clean (\(outstandingCount) outstanding, all have matching DB records)")
        }

        let normalizedAwaitingConfirmationStates = normalizeLegacyAwaitingConfirmationStates()
        if normalizedAwaitingConfirmationStates > 0 {
            logSync.info("🧹 STARTUP: Normalized \(normalizedAwaitingConfirmationStates) legacy awaitingConfirmation state(s)")
        }

        // One-shot watchdog: catch items stuck in awaitingConfirmation from a previous session.
        // This runs before reconciliation so stuck items are re-queued before the pump starts.
        performConfirmationWatchdogCheck()
        resumeDeferredWatchDeletes()

        // Now safe to reconcile (UI is ready, files are local, user won't notice delay)
        reconcileState()

        // Ensure any episodes marked for Watch sync are queued
        await ensurePreferredEpisodeSyncsAreQueued()

        // Demand-driven timer lifecycle: start health/watchdog timers only if transfers
        // are pending. Subsequent pump exits re-evaluate automatically.
        updateTimerLifecycleIfNeeded()

        logSync.info("📱 ✅ COORDINATOR: Deferred reconciliation complete")
    }

    private func observePlaybackHistoryChanges() {
        NotificationCenter.default.publisher(for: .playbackHistoryDidChange)
            .receive(on: RunLoop.main)
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    await self.ensurePreferredEpisodeSyncsAreQueued()
                }
            }
            .store(in: &cancellables)
    }

    /// Recover segment preparation jobs that were interrupted by app termination/background kill.
    func recoverInterruptedSegmentationPreparationsFromStartup() async {
        let defaults = UserDefaults.standard
        let keys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(segmentationRepairMarkerPrefix) }
        guard !keys.isEmpty else { return }

        logSync.info("🔧 RECOVERY: Found \(keys.count) interrupted segmentation repair marker(s)")

        // The in-memory segmentationRepairInFlight set is populated during the current process
        // lifetime. At startup, it should be empty since the process was freshly launched.
        // However, if reconciliation or ensurePreferredSyncs has already started a repair
        // before this recovery runs, those entries are legitimate and must not be cleared.
        // Only clear entries that have no corresponding UserDefaults marker (stale in-memory
        // artifacts from a previous call in this session that already completed).
        let markerIds = Set(keys.compactMap { key -> UUID? in
            let suffix = String(key.dropFirst(segmentationRepairMarkerPrefix.count))
            return UUID(uuidString: suffix)
        })
        let staleInFlightIds = segmentationRepairInFlight.subtracting(markerIds)
        if !staleInFlightIds.isEmpty {
            logSync.info("🔧 RECOVERY: Clearing \(staleInFlightIds.count) stale in-memory repair marker(s) with no persistent marker")
            segmentationRepairInFlight.subtract(staleInFlightIds)
        }

        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")

        for key in keys {
            let suffix = String(key.dropFirst(segmentationRepairMarkerPrefix.count))
            guard let audiobookId = UUID(uuidString: suffix) else {
                defaults.removeObject(forKey: key)
                continue
            }

            request.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
            request.fetchLimit = 1

            guard let audiobook = try? context.fetch(request).first else {
                defaults.removeObject(forKey: key)
                continue
            }

            guard audiobook.shouldSyncToWatch else {
                defaults.removeObject(forKey: key)
                continue
            }

            do {
                // Force-clear the in-memory entry for this audiobook ID before
                // attempting to reacquire the lease. The recovery is specifically
                // handling interrupted repairs from a previous session — the
                // in-memory entry is stale because the repair was interrupted
                // and never completed (no defer { releaseSegmentationRepairLease } ran).
                if segmentationRepairInFlight.contains(audiobookId) {
                    logSync.info("🔧 RECOVERY: Force-clearing stale in-memory repair marker for \(audiobookId)")
                    segmentationRepairInFlight.remove(audiobookId)
                }

                let lease = try acquireSegmentationRepairLease(for: audiobookId, allowStaleRecovery: true)
                await enqueueSegmentTransfer(
                    for: audiobook,
                    forceRepairIfLegacySingleSegment: true,
                    preAcquiredRepairLease: lease
                )
            } catch {
                logSync.warning("🔧 RECOVERY: Could not reacquire segmentation repair lease for \(audiobookId): \(error.localizedDescription)")
            }
        }
    }

    /// One-time migration: Copy any iCloud files to local app storage
    /// This prevents WCErrorCodeFileAccessDenied (7013) errors when syncing to Watch
    private func migrateICloudFilesToLocal() async {
        // CRITICAL: Skip if migration already completed in previous session
        let alreadyCompleted = hasCompletedMigration

        guard !alreadyCompleted else {
            logSync.info("✅ MIGRATION: Already completed in previous session, skipping")
            return
        }

        logSync.info("🔄 MIGRATION: First-time migration check starting...")

        // Use background context to avoid blocking main thread and prevent recursive save errors
        let backgroundContext = PersistenceController.shared.container.newBackgroundContext()
        backgroundContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy

        do {
            // STEP 1: Fetch audiobook info on background context (thread-safe)
            struct AudiobookMigrationInfo {
                let objectID: NSManagedObjectID
                let title: String
                let fileURL: URL
                let securityBookmark: Data?
                let audiobookID: UUID
            }

            let log = logSync // Capture logger to avoid Sendable warning
            let audiobooksToMigrate = try await backgroundContext.perform {
                let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
                let audiobooks = try backgroundContext.fetch(request)
                log.info("🔄 MIGRATION: Found \(audiobooks.count) total audiobooks")

                var migrationList: [AudiobookMigrationInfo] = []

                for audiobook in audiobooks {
                    guard let fileURL = audiobook.fileURL else { continue }

                    let fileURLIsICloud = fileURL.path.contains("/Mobile Documents/")
                    var bookmarkPointsToICloud = false

                    if let bookmarkData = audiobook.securityBookmark {
                        do {
                            var isStale = false
                            let bookmarkURL = try URL(
                                resolvingBookmarkData: bookmarkData,
                                options: [],
                                relativeTo: nil,
                                bookmarkDataIsStale: &isStale
                            )
                            if bookmarkURL.path.contains("/Mobile Documents/") {
                                bookmarkPointsToICloud = true
                            }
                        } catch {
                            // Bookmark resolution failed, will regenerate
                        }
                    }

                    // Only migrate if iCloud-based
                    if fileURLIsICloud || bookmarkPointsToICloud {
                        guard let audiobookID = audiobook.id else {
                            log.warning("⚠️ MIGRATION: Skipping audiobook without persisted UUID: \(audiobook.title ?? "Unknown", privacy: .public)")
                            continue
                        }
                        let info = AudiobookMigrationInfo(
                            objectID: audiobook.objectID,
                            title: audiobook.title ?? "Unknown",
                            fileURL: fileURL,
                            securityBookmark: audiobook.securityBookmark,
                            audiobookID: audiobookID
                        )
                        migrationList.append(info)
                    }
                }

                return migrationList
            }

            logSync.info("🔄 MIGRATION: \(audiobooksToMigrate.count) audiobook(s) need migration")

            // STEP 2: Perform file operations (NOT inside Core Data context)
            struct MigrationResult {
                let objectID: NSManagedObjectID
                let newFileURL: URL
                let newBookmark: Data?
            }

            var migrationResults: [MigrationResult] = []

            for info in audiobooksToMigrate {
                logSync.info("🔄 MIGRATION: Processing \(info.title)")

                let fileURLIsICloud = info.fileURL.path.contains("/Mobile Documents/")

                // Determine the final local URL
                let localURL: URL
                if fileURLIsICloud {
                    let localDir = StorageService.shared.documentsURL
                    let filename = info.audiobookID.uuidString + "." + info.fileURL.pathExtension
                    localURL = localDir.appendingPathComponent(filename)
                } else {
                    localURL = info.fileURL
                }

                // Copy if needed (fileURL is in iCloud and local copy doesn't exist)
                if fileURLIsICloud && !FileManager.default.fileExists(atPath: localURL.path) {
                    logSync.info("📁 MIGRATION: Copying \(info.title) to local storage...")

                    // Ensure iCloud file is downloaded first
                    try FileManager.default.startDownloadingUbiquitousItem(at: info.fileURL)

                    // Progressive backoff: 2s → 5s → 10s → 30s, 120s total timeout
                    let downloadStart = Date()
                    let maxPollTime: TimeInterval = 120
                    var pollInterval: UInt64 = 2_000_000_000
                    let maxPollInterval: UInt64 = 30_000_000_000
                    while Date().timeIntervalSince(downloadStart) < maxPollTime {
                        let values = try? info.fileURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
                        if values?.ubiquitousItemDownloadingStatus == .current {
                            logSync.info("✅ MIGRATION: iCloud file downloaded")
                            break
                        }
                        try? await Task.sleep(nanoseconds: pollInterval)
                        pollInterval = min(pollInterval * 5 / 3, maxPollInterval)
                    }

                    // Skip file if it didn't finish downloading within the timeout
                    let finalStatus = try? info.fileURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
                    if finalStatus?.ubiquitousItemDownloadingStatus != .current {
                        logSync.warning("⚠️ MIGRATION: Timeout waiting for iCloud file: \(info.title) — skipping after 120s")
                        continue
                    }

                    // Copy to local
                    try FileManager.default.copyItem(at: info.fileURL, to: localURL)
                    logSync.info("✅ MIGRATION: Copied \(info.title) successfully")
                }

                // Create new security-scoped bookmark for local file
                let newBookmark: Data?
                do {
                    newBookmark = try localURL.bookmarkData(
                        options: [],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )
                    logSync.info("🔐 MIGRATION: Created bookmark for \(info.title)")
                } catch {
                    logSync.warning("⚠️ MIGRATION: Bookmark creation failed (non-fatal): \(error.localizedDescription)")
                    newBookmark = nil
                }

                migrationResults.append(MigrationResult(
                    objectID: info.objectID,
                    newFileURL: localURL,
                    newBookmark: newBookmark
                ))
            }

            // STEP 3: Update Core Data on background context (thread-safe)
            if !migrationResults.isEmpty {
                try await backgroundContext.perform {
                    for result in migrationResults {
                        if let audiobook = try? backgroundContext.existingObject(with: result.objectID) as? Audiobook {
                            audiobook.fileURL = result.newFileURL
                            if let bookmark = result.newBookmark {
                                audiobook.securityBookmark = bookmark
                            }
                        }
                    }

                    try backgroundContext.save()
                }

                logSync.info("✅ MIGRATION: Migrated \(migrationResults.count) audiobook(s) to local storage")
                #if DEBUG
                print("✅ MIGRATION: Successfully migrated \(migrationResults.count) audiobook(s) from iCloud to local storage")
                #endif

                // STEP 4: Merge changes to viewContext so UI sees updated data
                await MainActor.run {
                    PersistenceController.shared.viewContext.refreshAllObjects()
                }
                logSync.info("✅ MIGRATION: Refreshed viewContext to reflect changes")
            } else {
                logSync.info("✅ MIGRATION: No iCloud files found - all audiobooks already local")
            }

            // Mark migration as complete - will not run again on subsequent app activations
            hasCompletedMigration = true
            logSync.info("✅ MIGRATION: Marked as complete, will not run again")

        } catch {
            logSync.error("❌ MIGRATION FAILED: \(error.localizedDescription)")
            #if DEBUG
            print("❌ MIGRATION FAILED: \(error.localizedDescription)")
            #endif
            // Don't mark as complete if migration failed - allow retry on next activation
        }
    }

    // MARK: - Public API
    
    /// Enqueue transfer for the specified audiobook
    func enqueueTransfer(for audiobook: Audiobook) {
        let title = audiobook.title ?? "Unknown"
        logSync.info("📱 🚀 SYNC START: Attempting to enqueue transfer for: \(title)")
        slog("SYNC START enqueue: title=\(title)")

        // Enforce segments-only policy for Watch sync.
        Task { @MainActor in
            await self.enqueueSegmentTransfer(for: audiobook, forceRepairIfLegacySingleSegment: true)
        }
    }

    private enum SegmentationPreparationError: LocalizedError {
        case alreadyInProgress

        var errorDescription: String? {
            switch self {
            case .alreadyInProgress:
                return "Segment preparation is already in progress."
            }
        }
    }

    /// Enqueue segment-based transfer for segmented audiobook
    private func enqueueSegmentTransfer(
        for audiobook: Audiobook,
        forceRepairIfLegacySingleSegment: Bool,
        forceRepairExistingSegments: Bool = false,
        preAcquiredRepairLease: SegmentationRepairLease? = nil
    ) async {
        let title = audiobook.title ?? "Unknown"
        logSync.info("📱 📦 SEGMENT SYNC: Starting segment-based transfer for: \(title)")

        guard let audiobookId = audiobook.id else {
            logSync.error("📱 ❌ SEGMENT SYNC FAILED: Audiobook has no ID")
            updateSyncState(.error, for: audiobook, error: "Audiobook has no ID")
            return
        }

        guard canEnqueueTransfer(lane: .segment) else {
            logSync.warning("📱 💾 SEGMENT SYNC: Deferring enqueue for \(title) due to watch free-space backpressure")
            return
        }

        do {
            let segmentObjectIDs = try await ensureSegmentsPreparedForSync(
                audiobook: audiobook,
                forceRepairIfLegacySingleSegment: forceRepairIfLegacySingleSegment,
                forceRepairExistingSegments: forceRepairExistingSegments,
                preAcquiredRepairLease: preAcquiredRepairLease
            )
            try await queueSegmentObjectIDsForTransfer(segmentObjectIDs, audiobookId: audiobookId)
        } catch let prepError as SegmentationPreparationError {
            switch prepError {
            case .alreadyInProgress:
                // Audiobook is already in preparingSegments — no state transition needed.
                // Calling updateSyncState(.preparingSegments) would be an invalid
                // self-transition (preparingSegments → preparingSegments) which the
                // state machine rejects, causing a spurious error log and potentially
                // cascading into an error state.
                logSync.info("📦 Segment preparation already in progress for \(title) — state unchanged")
            }
        } catch is CancellationError {
            logSync.info("📦 Segment preparation cancelled for \(title)")
        } catch let repairError as AudiobookSegmentationRepairService.RepairError {
            logSync.error("❌ Segment preparation failed for \(title): \(repairError.localizedDescription)")
            updateSyncState(.error, for: audiobook, error: repairError.localizedDescription, errorCode: repairError.errorCode)
        } catch {
            logSync.error("❌ Segment preparation failed for \(title): \(error.localizedDescription)")
            updateSyncState(.error, for: audiobook, error: error.localizedDescription)
        }
    }

    private func queueSegmentObjectIDsForTransfer(_ segmentObjectIDs: [NSManagedObjectID], audiobookId: UUID) async throws {
        let context = PersistenceController.shared.viewContext

        // Fetch segments by audiobook ID rather than resolving objectIDs.
        // The objectIDs were created on a background context and may not yet be
        // registered in the viewContext (even with automaticallyMergesChangesFromParent,
        // the merge is asynchronous). A database fetch is always consistent.
        let audiobookRequest = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        audiobookRequest.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
        audiobookRequest.fetchLimit = 1

        guard let audiobook = try context.fetch(audiobookRequest).first else {
            throw AudiobookSegmentationRepairService.RepairError.audiobookNotFound
        }

        let segmentRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        segmentRequest.predicate = NSPredicate(format: "audiobook == %@", audiobook)
        segmentRequest.sortDescriptors = [NSSortDescriptor(key: "segmentIndex", ascending: true)]

        let segments = try context.fetch(segmentRequest)

        guard !segments.isEmpty else {
            throw AudiobookSegmentationRepairService.RepairError.noSegmentsCreated
        }

        guard canEnqueueTransfer(lane: .segment) else {
            logSync.warning("📱 💾 SEGMENT SYNC: Deferring queued segment state updates due to watch free-space backpressure")
            return
        }

        // Determine current playback position so we can prioritise the relevant segment
        let playbackTime = (segments.first?.value(forKey: "audiobook") as? Audiobook)?.currentTime ?? 0.0
        let currentSegIdx: Int32? = {
            for seg in segments {
                let start = seg.value(forKey: "startTime") as? Double ?? 0.0
                let dur   = seg.value(forKey: "duration")  as? Double ?? 0.0
                let idx   = seg.value(forKey: "segmentIndex") as? Int32 ?? 0
                if playbackTime >= start && playbackTime < (start + dur) { return idx }
            }
            return nil
        }()

        var segmentsMarkedForSync = 0
        for segment in segments {
            if let syncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState {
                syncState.shouldSync = true
                syncState.state = "queued"
                syncState.progress = 0.0
                syncState.lastError = nil
                syncState.lastErrorCode = 0
                syncState.updatedAt = Date()
                syncState.priority = segmentPriority(for: segment, currentSegIdx: currentSegIdx)
                segmentsMarkedForSync += 1
            }
        }

        guard segmentsMarkedForSync > 0 else {
            throw AudiobookSegmentationRepairService.RepairError.noSegmentsCreated
        }

        try context.save()

        if let firstSegment = segments.first,
           let audiobook = firstSegment.value(forKey: "audiobook") as? Audiobook {
            syncAudiobookStateFromSegments(audiobook)
        }

        guard session != nil else {
            if let firstSegment = segments.first,
               let audiobook = firstSegment.value(forKey: "audiobook") as? Audiobook {
                updateSyncState(.error, for: audiobook, error: "WCSession not available")
            }
            throw NSError(
                domain: "WatchSyncCoordinator",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "WCSession not available"]
            )
        }

        await sendSegmentManifest(audiobookId: audiobookId, segments: segments)
        requestTransferPump(reason: "enqueueSegmentTransfer")
        AppDelegate.scheduleNextWatchSyncPump()
    }

    /// Returns the transfer priority for a segment based on proximity to the current playback position.
    ///
    /// Priority bands (lower = transferred first):
    ///   0          — current segment
    ///   1          — next segment
    ///   2          — next+1 segment
    ///   3          — one segment before current (skip-back safety)
    ///   100 + dist — forward segments ordered by distance ahead  (seg_23 < seg_24 < …)
    ///   10000 + idx — segments already behind playback (lowest urgency)
    private func segmentPriority(for segment: NSManagedObject, currentSegIdx: Int32?) -> Int32 {
        let idx = segment.value(forKey: "segmentIndex") as? Int32 ?? 0
        guard let cur = currentSegIdx else { return 100 + idx }
        let delta = idx - cur
        switch delta {
        case 0:        return 0
        case 1:        return 1
        case 2:        return 2
        case -1:       return 3
        case 3...:     return 100 + delta   // forward: ordered by distance ahead
        default:       return 10000 + idx   // behind playback: lowest urgency
        }
    }

    /// Resolves the current segment index for an audiobook based on its playback position.
    private func currentSegmentIndex(for audiobook: Audiobook, segments: [NSManagedObject]) -> Int32? {
        let playbackTime = audiobook.currentTime
        for seg in segments {
            let start = seg.value(forKey: "startTime") as? Double ?? 0.0
            let dur   = seg.value(forKey: "duration")  as? Double ?? 0.0
            let idx   = seg.value(forKey: "segmentIndex") as? Int32 ?? 0
            if playbackTime >= start && playbackTime < (start + dur) { return idx }
        }
        return nil
    }

    private func ensureSegmentsPreparedForSync(audiobook: Audiobook) async throws -> [NSManagedObjectID] {
        try await ensureSegmentsPreparedForSync(
            audiobook: audiobook,
            forceRepairIfLegacySingleSegment: false,
            forceRepairExistingSegments: false,
            preAcquiredRepairLease: nil
        )
    }

    private func ensureSegmentsPreparedForSync(
        audiobook: Audiobook,
        forceRepairIfLegacySingleSegment: Bool,
        forceRepairExistingSegments: Bool = false,
        preAcquiredRepairLease: SegmentationRepairLease?
    ) async throws -> [NSManagedObjectID] {
        let context = PersistenceController.shared.viewContext
        let existingSegments = try fetchSegments(for: audiobook, in: context)

        let requiresRepair: Bool
        if forceRepairExistingSegments {
            requiresRepair = true
        } else if existingSegments.isEmpty {
            requiresRepair = true
        } else if forceRepairIfLegacySingleSegment,
                  isLegacyFallbackSingleSegment(existingSegments, for: audiobook) {
            requiresRepair = true
        } else {
            requiresRepair = false
        }

        guard requiresRepair else {
            return existingSegments.map(\.objectID)
        }

        guard let audiobookId = audiobook.id else {
            throw AudiobookSegmentationRepairService.RepairError.missingAudiobookId
        }

        // Pre-check: if the source file doesn't exist, fail immediately rather than
        // acquiring a lease and starting repair only to fail deep in the pipeline.
        // This prevents infinite retry loops where reconciliation keeps re-enqueuing
        // audiobooks whose source files have been deleted.
        if !audiobookHasLocalSource(audiobook) {
            throw AudiobookSegmentationRepairService.RepairError.sourceFileMissing
        }

        let lease = try preAcquiredRepairLease ?? acquireSegmentationRepairLease(for: audiobookId)
        defer {
            releaseSegmentationRepairLease(lease)
        }

        updateSyncState(.preparingSegments, for: audiobook, progress: 0.0)

        let objectIDs = try await segmentationRepairService.repairSegments(
            for: audiobook.objectID,
            replaceExistingSegments: true,
            progress: { [weak self] fraction in
                Task { @MainActor in
                    guard let self else { return }
                    self.updateSyncState(.preparingSegments, for: audiobook, progress: fraction)
                }
            }
        )

        // Force the viewContext to merge pending changes from the background
        // context save before the caller tries to use the segments. This ensures
        // the subsequent fetch in queueSegmentObjectIDsForTransfer sees the new data.
        context.processPendingChanges()
        return objectIDs
    }

    private func fetchSegments(for audiobook: Audiobook, in context: NSManagedObjectContext) throws -> [NSManagedObject] {
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "audiobook == %@", audiobook)
        request.sortDescriptors = [NSSortDescriptor(key: "segmentIndex", ascending: true)]
        return try context.fetch(request)
    }

    private func isLegacyFallbackSingleSegment(_ segments: [NSManagedObject], for audiobook: Audiobook) -> Bool {
        guard segments.count == 1 else { return false }
        guard audiobook.duration > 5400 else { return false } // single segment is expected for short books
        guard let segment = segments.first else { return false }

        let segmentIndex = segment.value(forKey: "segmentIndex") as? Int32 ?? -1
        guard segmentIndex == 0 else { return false }

        let isChapterBased = segment.value(forKey: "isChapterBased") as? Bool ?? false
        guard !isChapterBased else { return false }

        let segmentDuration = segment.value(forKey: "duration") as? Double ?? 0
        return abs(segmentDuration - audiobook.duration) < 10
    }

    /// Check whether an audiobook has a local source file available for segmentation.
    /// Mirrors the source-resolution logic in AudiobookSegmentationRepairService.loadSourceMetadata.
    private func audiobookHasLocalSource(_ audiobook: Audiobook) -> Bool {
        let fm = FileManager.default

        // Check localMirrorRelativePath first (preferred source)
        if let rel = audiobook.value(forKey: "localMirrorRelativePath") as? String,
           !rel.isEmpty {
            let mirrorURL = StorageService.shared.appSupportURL.appendingPathComponent(rel)
            if fm.fileExists(atPath: mirrorURL.path) {
                return true
            }
        }

        // Check fileURL (original import location)
        if let fileURL = audiobook.fileURL,
           fm.fileExists(atPath: fileURL.path) {
            return true
        }

        // Check source parts (multi-part audiobooks) — at least one part file must exist on disk.
        // sourceParts.count > 0 is not sufficient: if all part files have been deleted, the
        // repair service will reach sourceFileMissing and the sync will loop indefinitely.
        if let sourceParts = audiobook.value(forKey: "sourceParts") as? NSOrderedSet {
            for case let part as NSManagedObject in sourceParts {
                if let rel = part.value(forKey: "fileRelativePath") as? String, !rel.isEmpty {
                    let candidate = StorageService.shared.resolve(relativePath: rel)
                    if fm.fileExists(atPath: candidate.path) { return true }
                }
                if let fileURL = part.value(forKey: "fileURL") as? URL,
                   fm.fileExists(atPath: fileURL.path) { return true }
            }
        }

        return false
    }

    private func segmentationRepairMarkerKey(for audiobookId: UUID) -> String {
        "\(segmentationRepairMarkerPrefix)\(audiobookId.uuidString)"
    }

    func acquireSegmentationRepairLease(
        for audiobookId: UUID,
        allowStaleRecovery: Bool = false
    ) throws -> SegmentationRepairLease {
        if segmentationRepairInFlight.contains(audiobookId) {
            throw SegmentationPreparationError.alreadyInProgress
        }

        if hasSegmentationRepairMarker(for: audiobookId) {
            if allowStaleRecovery && isSegmentationRepairStale(for: audiobookId) {
                clearSegmentationRepairMarker(for: audiobookId)
            } else {
                throw SegmentationPreparationError.alreadyInProgress
            }
        }

        segmentationRepairInFlight.insert(audiobookId)
        setSegmentationRepairMarker(for: audiobookId)
        return SegmentationRepairLease(audiobookId: audiobookId)
    }

    func releaseSegmentationRepairLease(_ lease: SegmentationRepairLease) {
        segmentationRepairInFlight.remove(lease.audiobookId)
        clearSegmentationRepairMarker(for: lease.audiobookId)
    }

    private func setSegmentationRepairMarker(for audiobookId: UUID) {
        let key = segmentationRepairMarkerKey(for: audiobookId)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
    }

    private func clearSegmentationRepairMarker(for audiobookId: UUID) {
        let key = segmentationRepairMarkerKey(for: audiobookId)
        UserDefaults.standard.removeObject(forKey: key)
    }

    private func clearAllSegmentationRepairMarkers() {
        let defaults = UserDefaults.standard
        let keys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(segmentationRepairMarkerPrefix) }
        for key in keys {
            defaults.removeObject(forKey: key)
        }
    }

    func hasSegmentationRepairMarker(for audiobookId: UUID) -> Bool {
        UserDefaults.standard.object(forKey: segmentationRepairMarkerKey(for: audiobookId)) != nil
    }

    private func segmentationRepairMarkerTimestamp(for audiobookId: UUID) -> TimeInterval? {
        UserDefaults.standard.object(forKey: segmentationRepairMarkerKey(for: audiobookId)) as? TimeInterval
    }

    private func isSegmentationRepairStale(for audiobookId: UUID) -> Bool {
        guard let timestamp = segmentationRepairMarkerTimestamp(for: audiobookId) else { return false }
        return Date().timeIntervalSince1970 - timestamp > segmentationRepairStaleThreshold
    }

    @discardableResult
    func normalizeLegacyAwaitingConfirmationStates(
        context overrideContext: NSManagedObjectContext? = nil
    ) -> Int {
        let context = overrideContext ?? PersistenceController.shared.viewContext
        var updatedCount = 0

        let segmentRequest = NSFetchRequest<SegmentSyncState>(entityName: "SegmentSyncState")
        segmentRequest.predicate = NSPredicate(format: "state == %@", "awaitingconfirmation")
        for syncState in (try? context.fetch(segmentRequest)) ?? [] {
            syncState.state = "awaitingConfirmation"
            syncState.updatedAt = Date()
            updatedCount += 1
        }

        let episodeRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        episodeRequest.predicate = NSPredicate(format: "state == %@", "awaitingconfirmation")
        for syncState in (try? context.fetch(episodeRequest)) ?? [] {
            syncState.state = "awaitingConfirmation"
            syncState.updatedAt = Date()
            updatedCount += 1
        }

        let audiobookRequest = NSFetchRequest<WatchSyncState>(entityName: "WatchSyncState")
        audiobookRequest.predicate = NSPredicate(format: "state == %@", "awaitingconfirmation")
        for syncState in (try? context.fetch(audiobookRequest)) ?? [] {
            syncState.state = SyncState.awaitingConfirmation.rawValue
            syncState.updatedAt = Date()
            updatedCount += 1
        }

        guard updatedCount > 0 else { return 0 }

        do {
            try context.save()
        } catch {
            logSync.error("🧹 STARTUP: Failed normalizing awaitingConfirmation states: \(error.localizedDescription)")
            return 0
        }

        return updatedCount
    }
    
    /// Cancel transfer for the specified audiobook
    func cancelTransfer(for audiobook: Audiobook, deleteOnWatch: Bool = true) {
        guard let audiobookId = audiobook.id else { return }

        logSync.info("Canceling transfer for audiobook: \(audiobook.title ?? "Unknown")")
        segmentationRepairService.cancelRepair(for: audiobookId)
        clearSegmentManifestFingerprint(for: audiobookId)

        // Cancel any active transfers for this audiobook
        let audiobookIdString = audiobookId.uuidString
        for (transferId, transfer) in activeTransfers {
            if let transferAudiobookIdString = transfer.file.metadata?["audiobookId"] as? String,
               transferAudiobookIdString == audiobookIdString {
                transfer.cancel()
                cleanupTransfer(transferId: transferId)
            }
        }

        cancelOutstandingFileTransfers { metadata in
            guard let transferAudiobookId = metadata["audiobookId"] as? String else { return false }
            return transferAudiobookId == audiobookIdString
        }

        // Update book-level state to idle and ensure shouldSync is false
        audiobook.shouldSyncToWatch = false
        updateSyncState(.idle, for: audiobook)
        if let s = audiobook.watchSyncState {
            s.setValue(false, forKey: "shouldSync")
            do { try PersistenceController.shared.viewContext.save() } catch { logSync.error("Core Data save failed: \(error)") }
        }

        // Reset all segment sync states for this audiobook
        let context = PersistenceController.shared.viewContext
        let segReq = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        segReq.predicate = NSPredicate(format: "audiobook == %@", audiobook)
        do {
            let segments = try context.fetch(segReq)
            var reset = 0
            for segment in segments {
                if let s = segment.value(forKey: "watchSyncState") as? NSManagedObject {
                    s.setValue(false, forKey: "shouldSync")
                    s.setValue("idle", forKey: "state")
                    s.setValue(0.0, forKey: "progress")
                    s.setValue(nil, forKey: "lastError")
                    s.setValue(0, forKey: "lastErrorCode")
                    s.setValue(Date(), forKey: "updatedAt")
                    reset += 1
                }
            }
            if reset > 0 { do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") } }
            logSync.info("Reset \(reset) segment sync states to idle for audiobook: \(audiobook.title ?? "Unknown")")
        } catch {
            logSync.error("Failed to reset segment states on cancel: \(error.localizedDescription)")
        }

        if deleteOnWatch {
            cancelDeferredDeleteOnWatch(for: audiobookId)
            requestDeleteOnWatch(for: audiobook)
        }
        segmentationRepairInFlight.remove(audiobookId)
        clearSegmentationRepairMarker(for: audiobookId)
        requestTransferPump(reason: "cancelTransfer")
    }

    @discardableResult
    func scheduleDeferredDeleteOnWatch(
        for audiobook: Audiobook,
        delay: TimeInterval? = nil
    ) -> Date? {
        guard let audiobookId = audiobook.id else { return nil }

        let deleteAt = Date().addingTimeInterval(delay ?? defaultDeferredWatchDeleteDelay)
        persistDeferredDelete(audiobookId: audiobookId, deleteAt: deleteAt)
        scheduleDeferredDeleteWorkItem(audiobookId: audiobookId, deleteAt: deleteAt)
        logSync.info("📤 WATCH DELETE DEFERRED: audiobookId=\(audiobookId), deleteAt=\(deleteAt)")
        return deleteAt
    }

    func cancelDeferredDeleteOnWatch(for audiobookId: UUID) {
        deferredWatchDeleteWorkItems[audiobookId]?.cancel()
        deferredWatchDeleteWorkItems.removeValue(forKey: audiobookId)
        removePersistedDeferredDelete(audiobookId: audiobookId)
        logSync.info("📤 WATCH DELETE CANCELLED: audiobookId=\(audiobookId)")
    }

    private func scheduleDeferredDeleteWorkItem(audiobookId: UUID, deleteAt: Date) {
        deferredWatchDeleteWorkItems[audiobookId]?.cancel()

        let remainingDelay = max(0, deleteAt.timeIntervalSinceNow)
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.processDeferredDeleteIfReady(audiobookId: audiobookId)
            }
        }

        deferredWatchDeleteWorkItems[audiobookId] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + remainingDelay, execute: workItem)
    }

    private func resumeDeferredWatchDeletes() {
        let pendingDeletes = persistedDeferredDeletes()
        guard !pendingDeletes.isEmpty else { return }

        for (audiobookId, deleteAt) in pendingDeletes {
            if deleteAt <= Date() {
                processDeferredDeleteIfReady(audiobookId: audiobookId)
            } else {
                scheduleDeferredDeleteWorkItem(audiobookId: audiobookId, deleteAt: deleteAt)
            }
        }
    }

    @discardableResult
    private func processDeferredDeleteIfReady(
        audiobookId: UUID,
        now: Date = Date(),
        sendDelete: Bool = true,
        context providedContext: NSManagedObjectContext? = nil
    ) -> Bool {
        guard let deleteAt = persistedDeferredDeletes()[audiobookId] else { return false }

        guard deleteAt <= now else {
            scheduleDeferredDeleteWorkItem(audiobookId: audiobookId, deleteAt: deleteAt)
            return false
        }

        deferredWatchDeleteWorkItems[audiobookId]?.cancel()
        deferredWatchDeleteWorkItems.removeValue(forKey: audiobookId)
        removePersistedDeferredDelete(audiobookId: audiobookId)

        let context = providedContext ?? PersistenceController.shared.viewContext
        let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        request.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
        request.fetchLimit = 1

        guard let audiobook = try? context.fetch(request).first else {
            logSync.info("📤 WATCH DELETE SKIPPED: audiobook missing, audiobookId=\(audiobookId)")
            return false
        }

        guard !audiobook.shouldSyncToWatch else {
            logSync.info("📤 WATCH DELETE SKIPPED: sync was re-enabled, audiobookId=\(audiobookId)")
            return false
        }

        if sendDelete {
            requestDeleteOnWatch(for: audiobook)
        }
        return true
    }

    private func persistedDeferredDeletes() -> [UUID: Date] {
        let raw = UserDefaults.standard.dictionary(forKey: deferredWatchDeleteDefaultsKey) as? [String: TimeInterval] ?? [:]
        return raw.reduce(into: [UUID: Date]()) { result, entry in
            guard let id = UUID(uuidString: entry.key) else { return }
            result[id] = Date(timeIntervalSince1970: entry.value)
        }
    }

    private func persistDeferredDelete(audiobookId: UUID, deleteAt: Date) {
        var raw = UserDefaults.standard.dictionary(forKey: deferredWatchDeleteDefaultsKey) as? [String: TimeInterval] ?? [:]
        raw[audiobookId.uuidString] = deleteAt.timeIntervalSince1970
        UserDefaults.standard.set(raw, forKey: deferredWatchDeleteDefaultsKey)
    }

    private func removePersistedDeferredDelete(audiobookId: UUID) {
        var raw = UserDefaults.standard.dictionary(forKey: deferredWatchDeleteDefaultsKey) as? [String: TimeInterval] ?? [:]
        raw.removeValue(forKey: audiobookId.uuidString)

        if raw.isEmpty {
            UserDefaults.standard.removeObject(forKey: deferredWatchDeleteDefaultsKey)
        } else {
            UserDefaults.standard.set(raw, forKey: deferredWatchDeleteDefaultsKey)
        }
    }

    #if DEBUG
    func deferredDeleteIsPendingForTesting(audiobookId: UUID) -> Bool {
        persistedDeferredDeletes()[audiobookId] != nil
    }

    func processDeferredDeleteIfReadyForTesting(
        audiobookId: UUID,
        now: Date,
        context: NSManagedObjectContext
    ) -> Bool {
        processDeferredDeleteIfReady(
            audiobookId: audiobookId,
            now: now,
            sendDelete: false,
            context: context
        )
    }

    func clearDeferredDeleteForTesting(audiobookId: UUID) {
        cancelDeferredDeleteOnWatch(for: audiobookId)
    }
    #endif

    /// Retry a previously failed audiobook watch sync without disabling sync preference.
    func retrySyncAfterError(for audiobook: Audiobook) {
        guard audiobook.id != nil else { return }

        // Pre-check: if the local source file is missing, retrying is pointless.
        // Set a specific error state instead of re-enqueueing into the same failure.
        if !audiobookHasLocalSource(audiobook) {
            logSync.warning("⚠️ Retry aborted for \(audiobook.title ?? "Unknown"): local source file is missing")
            updateSyncState(.error, for: audiobook, error: AudiobookSegmentationRepairService.RepairError.sourceFileMissing.localizedDescription, errorCode: AudiobookSegmentationRepairService.RepairError.sourceFileMissing.errorCode)
            return
        }

        audiobook.shouldSyncToWatch = true

        if let syncState = audiobook.syncState {
            syncState.lastError = nil
            syncState.lastErrorCode = 0
            syncState.updatedAt = Date()
            if syncState.state?.lowercased() == SyncState.error.rawValue {
                syncState.state = SyncState.idle.rawValue
                syncState.progress = 0.0
            }
            do { try PersistenceController.shared.viewContext.save() } catch { logSync.error("Core Data save failed: \(error)") }
        }

        Task { @MainActor in
            await self.enqueueSegmentTransfer(for: audiobook, forceRepairIfLegacySingleSegment: true)
        }
    }

    /// Ask the Watch to delete local copies of the audiobook
    func requestDeleteOnWatch(for audiobook: Audiobook) {
        guard let audiobookId = audiobook.id else { return }
        guard let session = session else { return }

        let payload: [String: Any] = [
            "action": "deleteAudiobook",
            "audiobookId": audiobookId.uuidString,
            "timestamp": Date().timeIntervalSince1970
        ]

        if session.isReachable {
            // Prefer immediate delivery when reachable
            session.sendMessage(payload, replyHandler: nil) { error in
                self.logSync.error("Failed to send deleteAudiobook message: \(error.localizedDescription)")
            }
            logSync.info("📤 REQUESTED WATCH DELETE (immediate): audiobookId=\(audiobookId)")
        } else {
            // Fallback: Queue for background delivery when Watch becomes available
            session.transferUserInfo(payload)
            logSync.info("📤 REQUESTED WATCH DELETE (queued): audiobookId=\(audiobookId)")
        }
    }

    /// Clear all pending transfers and reset sync states
    func clearQueue() {
        #if DEBUG
        print("📱 Clearing sync queue...")
        #endif
        logSync.info("Clearing sync queue")

        // Cancel all active transfers
        for (transferId, transfer) in activeTransfers {
            transfer.cancel()
            cleanupTransfer(transferId: transferId)
            #if DEBUG
            print("📱 Canceled active transfer: \(transferId)")
            #endif
        }
        activeTransfers.removeAll()

        // Cancel all outstanding WCSession file transfers
        if let session = session {
            for transfer in session.outstandingFileTransfers {
                let fileName = (transfer.file.metadata?["title"] as? String) ?? transfer.file.fileURL.lastPathComponent
                transfer.cancel()
                #if DEBUG
                print("📱 Canceled outstanding transfer: \(fileName)")
                #endif
            }
        }

        // Reset all audiobooks with pending sync states to idle
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "WatchSyncState")
        request.predicate = NSPredicate(format: "state IN %@", ["queued", "transferring"])

        do {
            let pendingStates = try context.fetch(request)
            for syncState in pendingStates {
                if let audiobook = syncState.value(forKey: "audiobook") as? Audiobook {
                    updateSyncState(.idle, for: audiobook)
                    #if DEBUG
                    print("📱 Reset sync state for: \(audiobook.title ?? "Unknown")")
                    #endif
                }
            }
            logSync.info("Reset \(pendingStates.count) pending sync states to idle")
        } catch {
            logSync.error("Failed to reset pending sync states: \(error.localizedDescription)")
        }

        // Also reset all segment-level sync states that are in the active queue states
        do {
            let segStateRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
            segStateRequest.predicate = NSPredicate(format: "watchSyncState.state IN %@", ["queued", "transferring", "awaitingConfirmation"])
            let segments = try context.fetch(segStateRequest)
            var resetCount = 0
            for segment in segments {
                // Use existing helper to update the segment sync state back to idle
                self.updateSegmentSyncState(segment, state: "idle", error: nil, progress: 0.0)
                resetCount += 1
            }
            #if DEBUG
            print("📱 Reset segment sync states to idle: \(resetCount)")
            #endif
            logSync.info("Reset segment sync states to idle: \(resetCount)")
        } catch {
            logSync.error("Failed to reset segment sync states: \(error.localizedDescription)")
        }

        // Reset all episode-level sync states that are in active queue states.
        // This ensures iPhone diagnostics "Clear Queue" truly clears episode backlog too.
        do {
            let episodeStateRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
            episodeStateRequest.predicate = NSPredicate(
                format: "state IN %@",
                ["queued", "transferring", "awaitingConfirmation"]
            )
            let episodeStates = try context.fetch(episodeStateRequest)
            for syncState in episodeStates {
                syncState.state = "idle"
                syncState.progress = 0.0
                syncState.lastError = nil
                syncState.lastErrorCode = 0
                syncState.updatedAt = Date()
            }
            if !episodeStates.isEmpty {
                try context.save()
            }
            logSync.info("Reset episode sync states to idle: \(episodeStates.count)")
        } catch {
            logSync.error("Failed to reset episode sync states: \(error.localizedDescription)")
        }

        segmentationRepairInFlight.removeAll()
        clearAllSegmentationRepairMarkers()
        resetSegmentFailureCircuitBreaker(reason: "clearQueue")
        resetEpisodeFailureCircuitBreaker(reason: "clearQueue")

        // Clear health monitor snapshots (all transfers are gone)
        outstandingProgressSnapshot.removeAll()
        outstandingProgressSnapshotTime.removeAll()

        #if DEBUG
        print("📱 Sync queue cleared successfully")
        #endif
        logSync.info("Sync queue cleared successfully")
    }
    
    /// Record the time the app entered the background, used by reconcileOnForegroundResume.
    func handleAppDidBackground() {
        lastBackgroundedTime = Date().timeIntervalSince1970
    }

    /// Lightweight foreground-resume check.
    /// Cancels orphaned outstanding transfers so pump slots are accurate.
    /// Only runs when the app was backgrounded for > 60 seconds.
    func reconcileOnForegroundResume() {
        let backgroundedDuration = Date().timeIntervalSince1970 - lastBackgroundedTime
        guard backgroundedDuration > 60 else { return }

        let cancelled = cancelOrphanedOutstandingTransfers(reason: "foregroundResume")
        if cancelled > 0 {
            logSync.info("🔄 FOREGROUND RESUME: Cancelled \(cancelled) orphaned outstanding transfer(s)")
            requestTransferPump(reason: "foregroundResumeOrphanClean")
        }
    }

    /// Reconcile sync state on app launch or reachability change
    func reconcileState(isManual: Bool = false) {
        logSync.debug("Starting sync state reconciliation")

        if isManual {
            resetSegmentFailureCircuitBreaker(reason: "manualReconcile")
            resetEpisodeFailureCircuitBreaker(reason: "manualReconcile")
        }

        // Debounce reconciliation to prevent multiple calls during app launch
        let now = Date().timeIntervalSince1970
        if now - self.lastReconciliationTime < 3.0 {
            logSync.info("⏭️ RECONCILIATION: Skipping (debounced - last run \(String(format: "%.1f", now - self.lastReconciliationTime))s ago)")
            requestTransferPump(reason: "reconcileDebounced")
            return
        }
        self.lastReconciliationTime = now

        // Note: Path migration is handled by MigrationService in AudaraApp.swift during app initialization

        // Run reconciliation asynchronously
        Task { [weak self] in
            guard let self = self else { return }
            await self.performStateReconciliation()
            await self.ensurePreferredSyncsAreQueued()
        }
    }

    @discardableResult
    func runFullWatchSyncReconcile(trigger: String) async -> [String: Any] {
        logSync.info("🔄 FULL RECONCILE: Starting full Watch sync reconcile (\(trigger))")

        resetSegmentFailureCircuitBreaker(reason: "fullReconcile:\(trigger)")
        resetEpisodeFailureCircuitBreaker(reason: "fullReconcile:\(trigger)")

        await performStateReconciliation()

        // On Deck is now a smart playlist resolved on demand; no
        // `OnDeckService.recomputeVisibleItemsAndNotifyWatch` bundle is
        // needed (plan §6/§7). The reconcile below already fans out sync
        // intent + watch list, and WCM invalidation refreshes the cached
        // On Deck payload on next pull.
        let context = PersistenceController.shared.viewContext
        WatchConnectivityManager.shared.invalidateOnDeckCache()
        WatchConnectivityManager.shared.sendAuthoritativeLibraryList()

        // Reset completed→idle for playlist episodes so they can be re-transferred
        // if the watch previously pruned them.
        recomputePlaylistSyncEligibility()

        PodcastDownloadManager.shared.reconcileProtectedReadinessDownloads(reason: "watch-diagnostics-\(trigger)")
        await ensurePreferredSyncsAreQueued()
        await ensurePreferredEpisodeSyncsAreQueued()
        requestTransferPump(reason: "fullWatchSyncReconcile:\(trigger)")
        updateTimerLifecycleIfNeeded()

        var summary = makeWatchSyncDiagnosticsSummary(requestSource: trigger, context: context)
        summary["reconcilePerformed"] = true
        summary["trigger"] = trigger
        logSync.info("🔄 FULL RECONCILE: Finished full Watch sync reconcile (\(trigger))")
        return summary
    }

    func makeWatchSyncDiagnosticsSummary(
        requestSource: String,
        context: NSManagedObjectContext = PersistenceController.shared.viewContext
    ) -> [String: Any] {
        var summary: [String: Any] = [
            "status": "detailed",
            "timestamp": Date().timeIntervalSince1970,
            "requestSource": requestSource
        ]

        let segmentSummary = makeSegmentDiagnosticsSummary(context: context)
        let episodeSummary = makeEpisodeDiagnosticsSummary(context: context)
        let combinedSummary = makeCombinedDiagnosticsSummary(
            segmentProgress: segmentSummary.progress,
            episodeProgress: episodeSummary.progress
        )

        summary["segmentStateCounts"] = segmentSummary.stateCounts
        summary["totalSegments"] = segmentSummary.total
        summary["syncProgress"] = segmentSummary.progress
        summary["segmentSyncProgress"] = segmentSummary.progress
        summary["episodeStateCounts"] = episodeSummary.stateCounts
        summary["episodeSyncProgress"] = episodeSummary.progress
        summary["combinedSyncProgress"] = combinedSummary
        summary["requiresReconcile"] = diagnosticsRequiresReconcile(combinedProgress: combinedSummary)

        if !segmentSummary.activeAudiobooks.isEmpty {
            summary["activeAudiobooks"] = segmentSummary.activeAudiobooks
        }
        if let error = segmentSummary.error ?? episodeSummary.error {
            summary["error"] = error
        }

        return summary
    }

    private func makeSegmentDiagnosticsSummary(
        context: NSManagedObjectContext
    ) -> (stateCounts: [String: Int], progress: [String: Any], total: Int, activeAudiobooks: [String: [String: Any]], error: String?) {
        let request = NSFetchRequest<NSManagedObject>(entityName: "SegmentSyncState")
        var stateCounts: [String: Int] = [:]
        var audiobookCounts: [String: [String: Any]] = [:]

        do {
            let states = try context.fetch(request)
            for segmentState in states {
                let state = canonicalDiagnosticsState(segmentState.value(forKey: "state") as? String)
                stateCounts[state, default: 0] += 1

                if let segment = segmentState.value(forKey: "segment") as? NSManagedObject,
                   let audiobook = segment.value(forKey: "audiobook") as? NSManagedObject,
                   let audiobookId = audiobook.value(forKey: "id") as? UUID,
                   let title = audiobook.value(forKey: "title") as? String {
                    let audiobookIdString = audiobookId.uuidString
                    if audiobookCounts[audiobookIdString] == nil {
                        audiobookCounts[audiobookIdString] = [
                            "title": title,
                            "states": [String: Int]()
                        ]
                    }
                    var counts = audiobookCounts[audiobookIdString]?["states"] as? [String: Int] ?? [:]
                    counts[state, default: 0] += 1
                    audiobookCounts[audiobookIdString]?["states"] = counts
                }
            }

            let progress = makeProgressDictionary(stateCounts: stateCounts, total: states.count, extraCounts: [:])
            let activeAudiobooks = audiobookCounts.filter { _, info in
                guard let states = info["states"] as? [String: Int] else { return false }
                return states.keys.contains { !["idle", "completed"].contains($0) }
            }
            return (stateCounts, progress, states.count, activeAudiobooks, nil)
        } catch {
            logSync.error("❌ DIAGNOSTICS: Failed to summarize segment sync state: \(error.localizedDescription)")
            return ([:], makeProgressDictionary(stateCounts: [:], total: 0, extraCounts: [:]), 0, [:], error.localizedDescription)
        }
    }

    private func makeEpisodeDiagnosticsSummary(
        context: NSManagedObjectContext
    ) -> (stateCounts: [String: Int], progress: [String: Any], error: String?) {
        var stateCounts: [String: Int] = [:]
        let stateRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")

        do {
            let syncStates = try context.fetch(stateRequest)
            let eligibleEpisodes = try eligiblePodcastEpisodesForWatchDiagnostics(in: context)
            let eligibleIDs = Set(eligibleEpisodes.map(\.objectID))

            var eligibleCount = 0
            var localReadyCount = 0
            var missingLocalFileCount = 0
            var needsQueueCount = 0
            var ineligibleSyncIntentCount = 0

            for syncState in syncStates {
                let state = canonicalDiagnosticsState(syncState.state)
                stateCounts[state, default: 0] += 1

                guard let episode = syncState.episode else { continue }
                if syncState.shouldSync,
                   !eligibleIDs.contains(episode.objectID),
                   state != "removed" {
                    ineligibleSyncIntentCount += 1
                }
            }

            for episode in eligibleEpisodes {
                guard episode.podcast?.subscribed != nil else { continue }
                eligibleCount += 1
                let state = canonicalDiagnosticsState(episode.watchSyncState?.state)
                let shouldSync = episode.watchSyncState?.shouldSync ?? false
                let isActiveOrDone = shouldSync && ["queued", "transferring", "awaitingConfirmation", "completed"].contains(state)
                let isRemoved = state == "removed"

                if resolveEpisodeFileURL(for: episode) == nil {
                    if !isRemoved {
                        missingLocalFileCount += 1
                    }
                    continue
                }

                localReadyCount += 1
                if !isActiveOrDone && !isRemoved {
                    needsQueueCount += 1
                }
            }

            let progress = makeProgressDictionary(
                stateCounts: stateCounts,
                total: syncStates.count,
                extraCounts: [
                    "eligible": eligibleCount,
                    "localReady": localReadyCount,
                    "missingLocalFile": missingLocalFileCount,
                    "needsQueue": needsQueueCount,
                    "ineligible": ineligibleSyncIntentCount,
                    "downloadsAllowed": UserDefaults.standard.bool(forKey: "autoCacheEpisodes") ? 1 : 0
                ]
            )
            return (stateCounts, progress, nil)
        } catch {
            logSync.error("❌ DIAGNOSTICS: Failed to summarize episode sync state: \(error.localizedDescription)")
            return ([:], makeProgressDictionary(stateCounts: [:], total: 0, extraCounts: [:]), error.localizedDescription)
        }
    }

    private func makeCombinedDiagnosticsSummary(
        segmentProgress: [String: Any],
        episodeProgress: [String: Any]
    ) -> [String: Any] {
        let keys = [
            "completed",
            "awaitingConfirmation",
            "queued",
            "transferring",
            "eligible",
            "localReady",
            "missingLocalFile",
            "needsQueue",
            "ineligible"
        ]
        var counts: [String: Int] = [:]
        for key in keys {
            counts[key] = (segmentProgress[key] as? Int ?? 0) + (episodeProgress[key] as? Int ?? 0)
        }
        counts["downloadsAllowed"] = episodeProgress["downloadsAllowed"] as? Int ?? 0
        counts["total"] = (segmentProgress["total"] as? Int ?? 0) + (episodeProgress["total"] as? Int ?? 0)
        counts["requiresReconcile"] = diagnosticsRequiresReconcile(combinedProgress: counts) ? 1 : 0
        var combined = counts as [String: Any]
        combined["summary"] = diagnosticsSummaryText(counts)
        return combined
    }

    private func makeProgressDictionary(
        stateCounts: [String: Int],
        total: Int,
        extraCounts: [String: Int]
    ) -> [String: Any] {
        var progress: [String: Any] = [
            "completed": stateCounts["completed"] ?? 0,
            "awaitingConfirmation": stateCounts["awaitingConfirmation"] ?? 0,
            "queued": stateCounts["queued"] ?? 0,
            "transferring": stateCounts["transferring"] ?? 0,
            "total": total
        ]
        for (key, value) in extraCounts {
            progress[key] = value
        }
        progress["summary"] = diagnosticsSummaryText(progress)
        return progress
    }

    private func diagnosticsSummaryText(_ counts: [String: Any]) -> String {
        let completed = counts["completed"] as? Int ?? 0
        let awaiting = counts["awaitingConfirmation"] as? Int ?? 0
        let queued = counts["queued"] as? Int ?? 0
        let transferring = counts["transferring"] as? Int ?? 0
        let needsQueue = counts["needsQueue"] as? Int ?? 0
        let missingLocal = counts["missingLocalFile"] as? Int ?? 0
        var parts = [
            "\(completed) completed",
            "\(awaiting) awaiting confirmation",
            "\(queued) queued",
            "\(transferring) transferring"
        ]
        if needsQueue > 0 {
            parts.append("\(needsQueue) ready to queue")
        }
        if missingLocal > 0 {
            parts.append("\(missingLocal) need download")
        }
        return parts.joined(separator: ", ")
    }

    private func diagnosticsRequiresReconcile(combinedProgress: [String: Any]) -> Bool {
        let awaiting = combinedProgress["awaitingConfirmation"] as? Int ?? 0
        let queued = combinedProgress["queued"] as? Int ?? 0
        let transferring = combinedProgress["transferring"] as? Int ?? 0
        let needsQueue = combinedProgress["needsQueue"] as? Int ?? 0
        let ineligible = combinedProgress["ineligible"] as? Int ?? 0
        let missingLocal = combinedProgress["missingLocalFile"] as? Int ?? 0
        let downloadsAllowed = (combinedProgress["downloadsAllowed"] as? Int ?? 0) > 0

        return awaiting > 0
            || needsQueue > 0
            || ineligible > 0
            || (queued > 0 && transferring == 0)
            || (downloadsAllowed && missingLocal > 0)
    }

    private func canonicalDiagnosticsState(_ rawState: String?) -> String {
        switch rawState?.lowercased() ?? "idle" {
        case "awaitingconfirmation":
            return "awaitingConfirmation"
        case "queued":
            return "queued"
        case "transferring":
            return "transferring"
        case "completed":
            return "completed"
        case "error":
            return "error"
        case "removed":
            return "removed"
        case "preparingsegments":
            return "preparingSegments"
        default:
            return "idle"
        }
    }

    private func eligiblePodcastEpisodesForWatchDiagnostics(in context: NSManagedObjectContext) throws -> [Episode] {
        var ordered: [Episode] = []
        var seen = Set<NSManagedObjectID>()

        for episode in SmartPlaylistSystemKey.onDeck.resolveEpisodes(in: context) where seen.insert(episode.objectID).inserted {
            ordered.append(episode)
        }
        for episode in try HomeFeedPolicy.visiblePodcastContinueListeningEpisodes(in: context) where seen.insert(episode.objectID).inserted {
            ordered.append(episode)
        }

        // Include episodes in syncToWatch playlists — including episodes expanded
        // from whole-show playlist items.
        for episode in try Self.syncedManualPlaylistEpisodes(in: context) where seen.insert(episode.objectID).inserted {
            ordered.append(episode)
        }
        for episode in try Self.syncedSmartPlaylistEpisodes(in: context) where seen.insert(episode.objectID).inserted {
            ordered.append(episode)
        }

        return ordered
    }

    
    // MARK: - Core Data State Management
    
    private enum SyncState: String {
        case idle = "idle"
        case preparingSegments = "preparingSegments"
        case queued = "queued"
        case transferring = "transferring" 
        case awaitingConfirmation = "awaitingConfirmation"
        case completed = "completed"
        case error = "error"
    }
    
    /// Validate state transitions to ensure logical flow (used for segments only)
    private nonisolated static func validateStateTransition(from currentState: String, to newState: String) -> Bool {
        let validTransitions: [String: Set<String>] = [
            "idle": ["queued", "completed"],
            "queued": ["transferring", "completed", "error", "idle"],
            "transferring": ["completed", "error", "awaitingconfirmation", "queued"],  // Allow queued for retry logic
            "awaitingconfirmation": ["completed", "error", "queued"],
            "completed": ["idle", "error", "queued"],  // Allow queued when Watch inventory shows deleted files
            "error": ["idle", "queued"]
        ]

        return validTransitions[currentState.lowercased()]?.contains(newState.lowercased()) ?? false
    }

    #if DEBUG
    nonisolated static func validateSegmentStateTransitionForTesting(from currentState: String, to newState: String) -> Bool {
        validateStateTransition(from: currentState, to: newState)
    }
    #endif
    
    /// Derive audiobook state from its segments (segment-driven state management)
    /// This is the single source of truth for audiobook sync state
    private func deriveAudiobookState(from audiobook: Audiobook) -> (state: SyncState, progress: Double) {
        if audiobook.shouldSyncToWatch,
           let audiobookId = audiobook.id,
           (segmentationRepairInFlight.contains(audiobookId) ||
            (hasSegmentationRepairMarker(for: audiobookId) && !isSegmentationRepairStale(for: audiobookId))) {
            let currentProgress = audiobook.syncState?.progress ?? 0.0
            return (.preparingSegments, currentProgress)
        }

        let context = audiobook.managedObjectContext ?? PersistenceController.shared.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "audiobook == %@ AND watchSyncState.shouldSync == YES", audiobook)
        
        guard let segments = try? context.fetch(request), !segments.isEmpty else {
            return (.idle, 0.0)
        }
        
        var queuedCount = 0
        var transferringCount = 0
        var awaitingCount = 0
        var completedCount = 0
        var errorCount = 0
        var totalProgress = 0.0
        
        for segment in segments {
            guard let syncState = segment.value(forKey: "watchSyncState") as? NSManagedObject else { continue }
            let state = syncState.value(forKey: "state") as? String ?? "idle"
            let progress = syncState.value(forKey: "progress") as? Double ?? 0.0
            totalProgress += progress
            
            switch state {
            case "queued": queuedCount += 1
            case "transferring": transferringCount += 1
            case "awaitingConfirmation": awaitingCount += 1
            case "completed": completedCount += 1
            case "error": errorCount += 1
            default: break
            }
        }
        
        let avgProgress = totalProgress / Double(segments.count)
        
        // Derive state based on segment distribution
        if errorCount > 0 {
            return (.error, avgProgress)
        } else if completedCount == segments.count {
            return (.completed, 1.0)
        } else if transferringCount > 0 || awaitingCount > 0 {
            return (.transferring, avgProgress)
        } else if queuedCount > 0 {
            return (.queued, avgProgress)
        } else {
            return (.idle, avgProgress)
        }
    }
    
    /// Sync audiobook state from segments (replaces independent state management)
    /// This ensures audiobook state is always consistent with segment states
    func syncAudiobookStateFromSegments(_ audiobook: Audiobook) {
        let (derivedState, derivedProgress) = deriveAudiobookState(from: audiobook)

        let context = audiobook.managedObjectContext ?? PersistenceController.shared.viewContext

        var syncState = audiobook.watchSyncState
        if syncState == nil {
            guard let entity = NSEntityDescription.entity(forEntityName: "WatchSyncState", in: context) else {
                logSync.error("Failed to get WatchSyncState entity description")
                return
            }
            syncState = WatchSyncState(entity: entity, insertInto: context)
            audiobook.setValue(syncState, forKey: "watchSyncState")
            syncState?.setValue(audiobook, forKey: "audiobook")
        }

        let currentState = syncState?.value(forKey: "state") as? String ?? "idle"

        // NO VALIDATION - audiobook state is derived from segments, not transitioned
        syncState?.setValue(derivedState.rawValue, forKey: "state")
        syncState?.setValue(derivedProgress, forKey: "progress")
        syncState?.setValue(Date(), forKey: "updatedAt")

        if derivedState == .error {
            let segmentRequest = NSFetchRequest<SegmentSyncState>(entityName: "SegmentSyncState")
            segmentRequest.predicate = NSPredicate(
                format: "segment.audiobook == %@ AND shouldSync == YES AND state == %@",
                audiobook,
                "error"
            )
            segmentRequest.fetchLimit = 1

            if let failedSegment = try? context.fetch(segmentRequest).first {
                syncState?.setValue(failedSegment.lastError, forKey: "lastError")
                syncState?.setValue(failedSegment.lastErrorCode, forKey: "lastErrorCode")
            }
        } else {
            syncState?.setValue(nil, forKey: "lastError")
            syncState?.setValue(0, forKey: "lastErrorCode")
        }

        // Handle onWatch flag
        if derivedState == .completed {
            syncState?.setValue(true, forKey: "onWatch")
            logSync.info("✅ SYNC COMPLETE: Audiobook marked as onWatch=true (derived from segments): \(audiobook.title ?? "Unknown")")
        } else if derivedState == .error || derivedState == .idle {
            syncState?.setValue(false, forKey: "onWatch")
            if let audiobookId = audiobook.id {
                clearSegmentManifestFingerprint(for: audiobookId)
            }
        }

        do {
            try context.save()
            if currentState != derivedState.rawValue {
                logSync.info("📊 STATE SYNC: Audiobook state synced from segments: \(currentState) → \(derivedState.rawValue) (\(audiobook.title ?? "Unknown"))")
            }
        } catch {
            logSync.error("Failed to sync audiobook state from segments: \(error.localizedDescription)")
        }
    }
    
    /// Update WatchSyncState Core Data entity (LEGACY/ERROR HANDLING ONLY)
    /// NOTE: For segment-based audiobooks during normal transfers, use syncAudiobookStateFromSegments() instead.
    /// This function should only be used for:
    /// - Setting error states
    /// - Setting idle states (cancellation, reset)
    /// - Monolithic (non-segmented) transfers (deprecated)
    private nonisolated static func validateAudiobookStateTransition(from currentState: String, to newState: String) -> Bool {
        let validTransitions: [String: Set<String>] = [
            "idle": ["preparingsegments", "queued", "error", "completed"],
            "preparingsegments": ["queued", "error", "idle"],
            "queued": ["transferring", "error", "idle", "preparingsegments"],
            "transferring": ["awaitingconfirmation", "completed", "error", "queued", "idle"],
            "awaitingconfirmation": ["completed", "error", "queued", "idle"],
            "completed": ["idle", "queued", "preparingsegments", "error"],
            "error": ["idle", "queued", "preparingsegments"]
        ]

        return validTransitions[currentState.lowercased()]?.contains(newState.lowercased()) ?? false
    }

    private func updateSyncState(_ state: SyncState, for audiobook: Audiobook, error: String? = nil, errorCode: Int = -1, progress: Double? = nil) {
        let context = PersistenceController.shared.viewContext

        // @MainActor + viewContext = main-thread direct access is safe and correct
        var syncState = audiobook.watchSyncState
        if syncState == nil {
            guard let entity = NSEntityDescription.entity(forEntityName: "WatchSyncState", in: context) else {
                self.logSync.error("Failed to get WatchSyncState entity description")
                return
            }
            syncState = WatchSyncState(entity: entity, insertInto: context)
            audiobook.setValue(syncState, forKey: "watchSyncState")
            syncState?.setValue(audiobook, forKey: "audiobook")
        }

        let currentState = syncState?.value(forKey: "state") as? String ?? "idle"
        
        // Allow same-state updates when only progress changes (e.g., preparingSegments progress updates).
        // The state machine rejects self-transitions, but progress-only updates within the same state
        // are valid and should not be treated as errors.
        let isSameStateTransition = currentState.lowercased() == state.rawValue.lowercased()
        if isSameStateTransition {
            // Same-state: only update progress, don't log an error
            if let progress = progress {
                syncState?.setValue(progress, forKey: "progress")
                syncState?.setValue(Date(), forKey: "updatedAt")
                do {
                    try context.save()
                } catch {
                    self.logSync.error("Failed to save progress update: \(error.localizedDescription)")
                }
            }
            return
        }
        
        guard Self.validateAudiobookStateTransition(from: currentState, to: state.rawValue) else {
            self.logSync.error("❌ Invalid audiobook state transition: \(currentState) -> \(state.rawValue)")
            return
        }

        syncState?.setValue(state.rawValue, forKey: "state")
        syncState?.setValue(Date(), forKey: "updatedAt")

        if let error = error {
            syncState?.setValue(error, forKey: "lastError")
            syncState?.setValue(Int32(errorCode), forKey: "lastErrorCode")
        } else {
            syncState?.setValue(nil, forKey: "lastError")
            syncState?.setValue(0, forKey: "lastErrorCode")
        }

        if let progress = progress {
            syncState?.setValue(progress, forKey: "progress")
        }

        // CRITICAL FIX: Set onWatch = true ONLY when genuinely completed
        if state == .completed {
            syncState?.setValue(true, forKey: "onWatch")
            self.logSync.info("✅ SYNC COMPLETE: Audiobook marked as onWatch=true for: \(audiobook.title ?? "Unknown")")
        } else if state == .error || state == .idle || state == .preparingSegments {
            // Clear onWatch flag for failed or idle states
            syncState?.setValue(false, forKey: "onWatch")
        }

        // Save changes
        do {
            try context.save()
            self.logSync.debug("Updated sync state to \(state.rawValue) for audiobook: \(audiobook.title ?? "Unknown")")
        } catch {
            self.logSync.error("Failed to save sync state update: \(error.localizedDescription)")
        }
    }
    
    // MARK: - File Preparation for Transfer

    private func prepareFileForTransfer(_ fileURL: URL, for audiobook: Audiobook) async throws -> URL {
        // Files should already be in our sandbox after migration
        return fileURL
    }

    func getFileSize(url: URL) -> Int64 {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return attributes[.size] as? Int64 ?? 0
        } catch {
            logSync.error("Failed to get file size for \(url.lastPathComponent): \(error.localizedDescription)")
            return 0
        }
    }

    func updateWatchAvailableStorageSnapshot(_ availableStorageBytes: Int64?, _ totalStorageBytes: Int64? = nil) {
        guard let availableStorageBytes else { return }
        let wasBackpressured = isWatchStorageBackpressureActive()
        watchAvailableStorageBytes = availableStorageBytes
        if let total = totalStorageBytes {
            watchTotalStorageBytes = total
        }
        watchStorageUpdatedAt = Date()
        let isBackpressured = isWatchStorageBackpressureActive()
        logSync.info("💾 WATCH STORAGE SNAPSHOT: available=\(availableStorageBytes / (1024 * 1024))MB total=\((watchTotalStorageBytes ?? 0) / (1024 * 1024))MB backpressure=\(isBackpressured)")
        if wasBackpressured && !isBackpressured {
            logSync.info("💾 BACKPRESSURE: Watch free-space backpressure cleared, re-evaluating queued sync preferences")
            Task { @MainActor in
                await ensurePreferredSyncsAreQueued()
                await ensurePreferredEpisodeSyncsAreQueued()
            }
            requestTransferPump(reason: "watchStorageRecovered")
        }
    }

    private func isWatchStorageFailure(reason: String?, error: String) -> Bool {
        if reason == WatchFileFailureReason.insufficientStorage {
            return true
        }

        return error == WatchFileFailureReason.insufficientStorageMessage
    }

    private func cancelTransfersForAudiobook(_ audiobookId: UUID) {
        let audiobookIdString = audiobookId.uuidString
        let activeTransferIDs = activeTransfers.compactMap { entry -> String? in
            guard let transferAudiobookId = entry.value.file.metadata?["audiobookId"] as? String,
                  transferAudiobookId == audiobookIdString else {
                return nil
            }
            return entry.key
        }

        for transferId in activeTransferIDs {
            activeTransfers[transferId]?.cancel()
            cleanupTransfer(transferId: transferId)
        }

        cancelOutstandingFileTransfers { metadata in
            guard let transferAudiobookId = metadata["audiobookId"] as? String else { return false }
            return transferAudiobookId == audiobookIdString
        }
    }

    private func stopAudiobookSyncForStorageFailure(_ audiobook: Audiobook, errorMessage: String) {
        guard let audiobookId = audiobook.id else { return }

        cancelTransfersForAudiobook(audiobookId)

        let context = PersistenceController.shared.viewContext
        let segmentRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        segmentRequest.predicate = NSPredicate(format: "audiobook == %@", audiobook)
        let segments = (try? context.fetch(segmentRequest)) ?? []

        for segment in segments {
            guard let syncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState else { continue }

            syncState.shouldSync = false
            syncState.updatedAt = Date()

            let currentState = (syncState.state ?? "idle").lowercased()
            if currentState != "completed" {
                syncState.state = "error"
                syncState.progress = 0.0
                syncState.lastError = errorMessage
                syncState.lastErrorCode = -1
                syncState.lastTransferId = nil
            }
        }

        guard let syncState = audiobook.getOrCreateSyncState(in: context) else { return }
        syncState.shouldSync = false
        syncState.state = SyncState.error.rawValue
        syncState.progress = 0.0
        syncState.lastError = errorMessage
        syncState.lastErrorCode = -1
        syncState.onWatch = false
        syncState.updatedAt = Date()
        clearSegmentManifestFingerprint(for: audiobookId)

        do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
    }

    func isWatchStorageBackpressureActive() -> Bool {
        guard let available = watchAvailableStorageBytes else { return false }
        return available < watchFreeSpaceBackpressureThresholdBytes
    }

    func canEnqueueTransfer(lane: TransferLane) -> Bool {
        guard isWatchStorageBackpressureActive() else { return true }
        let available = watchAvailableStorageBytes ?? 0
        let laneLabel = lane == .episode ? "episode" : "segment"
        logSync.warning("💾 BACKPRESSURE: Skipping \(laneLabel) enqueue, watch available storage \(available / (1024 * 1024))MB is below free-space threshold \(self.watchFreeSpaceBackpressureThresholdBytes / (1024 * 1024))MB")
        return false
    }

    func resetSegmentFailureCircuitBreaker(reason: String) {
        let previousFailures = segmentFailureCount
        let wasTripped = isSegmentCircuitBreakerTripped
        segmentFailureCount = 0
        isSegmentCircuitBreakerTripped = false
        segmentCircuitBreakerTrippedAt = nil
        if wasTripped || previousFailures > 0 {
            logSync.info("🔁 CIRCUIT BREAKER: Segment lane reset (\(reason))")
        }
    }

    func resetEpisodeFailureCircuitBreaker(reason: String) {
        let previousFailures = episodeFailureCount
        let wasTripped = isEpisodeCircuitBreakerTripped
        episodeFailureCount = 0
        isEpisodeCircuitBreakerTripped = false
        episodeCircuitBreakerTrippedAt = nil
        if wasTripped || previousFailures > 0 {
            logSync.info("🔁 CIRCUIT BREAKER: Episode lane reset (\(reason))")
        }
    }

    private func recordSegmentFailureForCircuitBreaker(error: String) {
        segmentFailureCount += 1
        logSync.warning("⚠️ CIRCUIT BREAKER: Segment lane failure \(self.segmentFailureCount)/\(self.circuitBreakerFailureThreshold): \(error)")
        if segmentFailureCount >= circuitBreakerFailureThreshold {
            isSegmentCircuitBreakerTripped = true
            segmentCircuitBreakerTrippedAt = Date()
            logSync.error("⛔️ CIRCUIT BREAKER: Segment lane paused after \(self.segmentFailureCount) consecutive failures")
        }
    }

    func recordEpisodeFailureForCircuitBreaker(error: String) {
        episodeFailureCount += 1
        logSync.warning("⚠️ CIRCUIT BREAKER: Episode lane failure \(self.episodeFailureCount)/\(self.circuitBreakerFailureThreshold): \(error)")
        if episodeFailureCount >= circuitBreakerFailureThreshold {
            isEpisodeCircuitBreakerTripped = true
            episodeCircuitBreakerTrippedAt = Date()
            logSync.error("⛔️ CIRCUIT BREAKER: Episode lane paused after \(self.episodeFailureCount) consecutive failures")
        }
    }
    
    // MARK: - Transfer Cleanup (shared by segment and legacy paths)

    func cleanupTransfer(transferId: String) {
        // Remove from active transfers
        activeTransfers.removeValue(forKey: transferId)

        // Invalidate and remove progress observer
        progressObservers[transferId]?.invalidate()
        progressObservers.removeValue(forKey: transferId)

        // Clean up progress tracking
        lastProgressUpdate.removeValue(forKey: transferId)
    }

    
    // MARK: - Segment Transfer Management

    func requestTransferPump(reason: String) {
        if isTransferPumpRunning {
            transferPumpRequestedWhileRunning = true
            return
        }

        isTransferPumpRunning = true
        transferPumpRequestedWhileRunning = false

        Task { @MainActor in
            var nextReason = reason

            while true {
                await self.runTransferPump(initialReason: nextReason)
                guard self.transferPumpRequestedWhileRunning else {
                    self.isTransferPumpRunning = false
                    // Re-evaluate timer lifecycle now that the pump is idle.
                    // If the queue is empty and no outstanding transfers remain,
                    // this stops the health monitor and confirmation watchdog.
                    self.updateTimerLifecycleIfNeeded()
                    return
                }
                self.transferPumpRequestedWhileRunning = false
                nextReason = "coalesced"
            }
        }
    }

    func kickQueuesOnConnectivityEvent(reason: String) {
        requestTransferPump(reason: "connectivity:\(reason)")
    }

    /// Runs a single transfer pump cycle synchronously and returns when it completes.
    /// Use from BGTask workflows so that `WCSession.transferFile()` calls are issued
    /// before the background task marks itself complete and the OS suspends the app.
    func runOneShotTransferPump(reason: String) async {
        await runTransferPump(initialReason: reason)
    }

    private func canAttemptWatchFileTransfers(queuedEpisodes: Int, queuedSegments: Int) -> Bool {
        guard let session else {
            if queuedEpisodes > 0 || queuedSegments > 0 {
                logSync.info("📲 PUMP: WCSession unavailable, skipping transfer attempts")
            }
            return false
        }

        guard session.isWatchAppInstalled else {
            if queuedEpisodes > 0 || queuedSegments > 0 {
                logSync.info("📲 PUMP: Watch app not installed, skipping transfer attempts")
            }
            return false
        }

        return true
    }

    private func runTransferPump(initialReason: String) async {
        while true {
            let load = effectiveTransferLoad()
            let freeSlots = maxConcurrentTransfers - load.activeUnionCount
            let queuedEpisodes = queuedEpisodeCount()
            let queuedSegments = queuedSegmentCount()
            let activeEpisodes = activeEpisodeTransferCount()
            let activeSegments = activeSegmentTransferCount()

            logPumpSnapshotIfNeeded(
                reason: initialReason,
                load: load,
                queuedEpisodes: queuedEpisodes,
                queuedSegments: queuedSegments
            )

            guard canAttemptWatchFileTransfers(
                queuedEpisodes: queuedEpisodes,
                queuedSegments: queuedSegments
            ) else { return }

            guard freeSlots > 0 else {
                if queuedEpisodes > 0 || queuedSegments > 0 {
                    logSync.info("📲 PUMP: All slots full — episodes=\(activeEpisodes)/\(maxConcurrentEpisodeTransfers) segments=\(activeSegments) total=\(load.activeUnionCount)/\(maxConcurrentTransfers)")
                    triggerImmediateHealthCheckIfNeeded(reason: "pumpBlocked")
                }
                return
            }
            guard queuedEpisodes > 0 || queuedSegments > 0 else { return }

            // Per-lane slot enforcement: cap episode transfers so segments always
            // have at least one slot when segments are queued. This prevents episode
            // starvation of audiobook segment transfers.
            let episodeSlotsAvailable = maxConcurrentEpisodeTransfers - activeEpisodes
            let segmentSlotsAvailable = freeSlots  // segments can use any free slot

            let preferredLane: TransferLane
            if queuedEpisodes > 0 && queuedSegments > 0 {
                // Audiobook segments take priority over podcast episodes.
                // Exception: user-initiated (priority-0) episodes get one slot
                // so tapping play on a podcast isn't blocked by a long audiobook sync.
                if hasUserInitiatedQueuedEpisode(), activeEpisodes == 0 {
                    preferredLane = .episode
                } else {
                    preferredLane = .segment
                }
            } else if queuedEpisodes > 0 {
                preferredLane = .episode
            } else {
                preferredLane = .segment
            }

            // Check per-lane availability before starting
            if preferredLane == .episode && episodeSlotsAvailable <= 0 {
                // Episode lane is full — try segment lane if segments are queued
                if queuedSegments > 0 && segmentSlotsAvailable > 0 {
                    let started = await startOneTransfer(in: .segment)
                    guard started else { return }
                    continue
                }
                logSync.info("📲 PUMP: Episode lane full (\(activeEpisodes)/\(maxConcurrentEpisodeTransfers)), waiting for slot")
                return
            }

            let startedPrimary = await startOneTransfer(in: preferredLane)
            var startedLane: TransferLane? = startedPrimary ? preferredLane : nil

            // Fall back to the other lane if the preferred couldn't start (e.g. circuit breaker).
            if !startedPrimary, queuedEpisodes > 0, queuedSegments > 0 {
                let fallback: TransferLane = preferredLane == .segment ? .episode : .segment
                // Check per-lane cap for fallback too
                if fallback == .episode && episodeSlotsAvailable <= 0 {
                    // Can't fall back to episode lane either
                } else if await startOneTransfer(in: fallback) {
                    startedLane = fallback
                }
            }

            guard let lane = startedLane else { return }
            // nextLanePreference is no longer used for segments vs episodes,
            // but keep it updated in case it's referenced elsewhere.
            if queuedEpisodes > 0 && queuedSegments > 0 {
                nextLanePreference = lane == .episode ? .segment : .episode
            }
        }
    }

    private func startOneTransfer(in lane: TransferLane) async -> Bool {
        if lane == .segment && isSegmentCircuitBreakerTripped {
            if let trippedAt = segmentCircuitBreakerTrippedAt,
               Date().timeIntervalSince(trippedAt) >= circuitBreakerAutoResetInterval {
                resetSegmentFailureCircuitBreaker(reason: "autoResetAfterCooldown")
            } else {
                logSync.warning("⛔️ CIRCUIT BREAKER: Segment lane paused after \(self.segmentFailureCount) consecutive failures")
                return false
            }
        }
        if lane == .episode && isEpisodeCircuitBreakerTripped {
            if let trippedAt = episodeCircuitBreakerTrippedAt,
               Date().timeIntervalSince(trippedAt) >= circuitBreakerAutoResetInterval {
                resetEpisodeFailureCircuitBreaker(reason: "autoResetAfterCooldown")
            } else {
                logSync.warning("⛔️ CIRCUIT BREAKER: Episode lane paused after \(self.episodeFailureCount) consecutive failures")
                return false
            }
        }

        switch lane {
        case .episode:
            return await startNextEpisodeTransferIfPossible()
        case .segment:
            return await startNextSegmentTransferIfPossible()
        }
    }

    private func logPumpSnapshotIfNeeded(reason: String, load: EffectiveTransferLoad, queuedEpisodes: Int, queuedSegments: Int) {
        let freeSlots = max(0, maxConcurrentTransfers - load.activeUnionCount)
        let snapshot = [
            "reason=\(reason)",
            "queuedEpisodes=\(queuedEpisodes)",
            "queuedSegments=\(queuedSegments)",
            "activeLocal=\(load.localCount)",
            "activeOutstanding=\(load.outstandingCount)",
            "activeUnion=\(load.activeUnionCount)",
            "freeSlots=\(freeSlots)"
        ].joined(separator: " ")

        guard snapshot != lastPumpSnapshotKey else { return }
        lastPumpSnapshotKey = snapshot
        logSync.info("📲 PUMP: \(snapshot)")
    }

    private func queuedEpisodeCount() -> Int {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        request.predicate = NSPredicate(format: "state == %@ AND shouldSync == YES", "queued")
        do {
            return try context.count(for: request)
        } catch {
            logSync.error("📲 Failed counting queued episodes: \(error.localizedDescription)")
            return 0
        }
    }

    /// Whether any user-initiated (priority == 0) episodes are queued for transfer.
    private func hasUserInitiatedQueuedEpisode() -> Bool {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        request.predicate = NSPredicate(format: "state == %@ AND shouldSync == YES AND priority == 0", "queued")
        request.fetchLimit = 1
        return ((try? context.count(for: request)) ?? 0) > 0
    }

    private func queuedSegmentCount() -> Int {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "watchSyncState.state == %@ AND watchSyncState.shouldSync == YES", "queued")
        do {
            return try context.count(for: request)
        } catch {
            logSync.error("📦 Failed counting queued segments: \(error.localizedDescription)")
            return 0
        }
    }

    /// Lightweight count of items awaiting confirmation across all three sync-state entities.
    /// Uses `context.count(for:)` (no object faulting) to keep the check cheap.
    private func awaitingConfirmationCount() -> Int {
        let context = PersistenceController.shared.viewContext
        let states = ["awaitingConfirmation"]
        var total = 0

        let segReq = NSFetchRequest<NSManagedObject>(entityName: "SegmentSyncState")
        segReq.predicate = NSPredicate(format: "state IN %@", states)
        total += (try? context.count(for: segReq)) ?? 0

        let epReq = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        epReq.predicate = NSPredicate(format: "state IN %@ AND shouldSync == YES", states)
        total += (try? context.count(for: epReq)) ?? 0

        let abReq = NSFetchRequest<WatchSyncState>(entityName: "WatchSyncState")
        abReq.predicate = NSPredicate(format: "state IN %@ AND shouldSync == YES", states)
        total += (try? context.count(for: abReq)) ?? 0

        return total
    }

    /// Count currently active episode transfers across both the local dict and WCSession outstanding list.
    /// Used by the pump to enforce fair slot sharing when segments are also queued.
    private func activeEpisodeTransferCount() -> Int {
        var seen = Set<String>()
        var count = 0
        for (transferId, transfer) in activeTransfers
            where (transfer.file.metadata?["isEpisode"] as? Bool) == true {
            let key = (transfer.file.metadata?["transferUUID"] as? String) ?? "local:\(transferId)"
            if seen.insert(key).inserted { count += 1 }
        }
        for transfer in session?.outstandingFileTransfers ?? []
            where (transfer.file.metadata?["isEpisode"] as? Bool) == true {
            let key = (transfer.file.metadata?["transferUUID"] as? String)
                      ?? "file:\(transfer.file.fileURL.lastPathComponent)"
            if seen.insert(key).inserted { count += 1 }
        }
        return count
    }

    private func activeSegmentTransferCount() -> Int {
        var seen = Set<String>()
        var count = 0
        for (transferId, transfer) in activeTransfers
            where (transfer.file.metadata?["isEpisode"] as? Bool) != true {
            let key = (transfer.file.metadata?["transferUUID"] as? String) ?? "local:\(transferId)"
            if seen.insert(key).inserted { count += 1 }
        }
        for transfer in session?.outstandingFileTransfers ?? []
            where (transfer.file.metadata?["isEpisode"] as? Bool) != true {
            let key = (transfer.file.metadata?["transferUUID"] as? String)
                      ?? "file:\(transfer.file.fileURL.lastPathComponent)"
            if seen.insert(key).inserted { count += 1 }
        }
        return count
    }

    private func startNextEpisodeTransferIfPossible() async -> Bool {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        request.predicate = NSPredicate(format: "state == %@ AND shouldSync == YES", "queued")
        request.sortDescriptors = [
            NSSortDescriptor(key: "priority", ascending: true),
            NSSortDescriptor(key: "updatedAt", ascending: true)
        ]
        request.fetchLimit = maxQueuedEpisodes + 5  // Small buffer above cap; never leaves items unseen

        do {
            let queuedStates = try context.fetch(request)
            for syncState in queuedStates {
                guard let episode = syncState.episode else {
                    syncState.state = "error"
                    syncState.lastError = "Missing episode relationship"
                    syncState.updatedAt = Date()
                    continue
                }

                if await startEpisodeTransfer(episode: episode, syncState: syncState) {
                    return true
                }
            }
            do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
        } catch {
            logSync.error("📲 ❌ Failed to fetch episode queue: \(error.localizedDescription)")
        }
        return false
    }

    /// Re-calculate priorities for queued segments based on current playback position.
    /// Called before each pump selection so priorities stay fresh during active listening.
    private func refreshQueuedSegmentPriorities() {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "watchSyncState.state == %@ AND watchSyncState.shouldSync == YES", "queued")

        guard let queued = try? context.fetch(request), !queued.isEmpty else { return }

        // Group by audiobook, then re-prioritize within each group.
        var byAudiobook: [UUID: (audiobook: Audiobook, segments: [NSManagedObject])] = [:]
        for seg in queued {
            guard let audiobook = seg.value(forKey: "audiobook") as? Audiobook,
                  let abId = audiobook.id else { continue }
            byAudiobook[abId, default: (audiobook: audiobook, segments: [])].segments.append(seg)
        }

        var didChange = false
        for (_, entry) in byAudiobook {
            let curIdx = currentSegmentIndex(for: entry.audiobook, segments: entry.segments)
            for seg in entry.segments {
                let newPriority = segmentPriority(for: seg, currentSegIdx: curIdx)
                if let syncState = seg.value(forKey: "watchSyncState") as? NSManagedObject {
                    let current = syncState.value(forKey: "priority") as? Int32 ?? 0
                    if current != newPriority {
                        syncState.setValue(newPriority, forKey: "priority")
                        didChange = true
                    }
                }
            }
        }

        if didChange {
            do { try context.save() } catch { logSync.error("Failed to save refreshed segment priorities: \(error)") }
        }
    }

    private func startNextSegmentTransferIfPossible() async -> Bool {
        refreshQueuedSegmentPriorities()

        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "watchSyncState.state == %@ AND watchSyncState.shouldSync == YES", "queued")
        request.sortDescriptors = [
            NSSortDescriptor(key: "watchSyncState.priority", ascending: true),
            NSSortDescriptor(key: "segmentIndex", ascending: true)
        ]
        request.fetchLimit = 200

        do {
            var candidates = try context.fetch(request)
            while !candidates.isEmpty {
                guard let selected = selectNextSegmentCandidate(from: candidates) else { break }
                candidates.removeAll { $0.objectID == selected.objectID }

                guard let audiobook = selected.value(forKey: "audiobook") as? Audiobook else {
                    updateSegmentSyncState(selected, state: "error", error: "Missing audiobook relationship")
                    continue
                }

                guard let audiobookId = audiobook.id else {
                    updateSegmentSyncState(selected, state: "error", error: "Missing audiobook ID")
                    continue
                }

                if await startSegmentTransfer(segment: selected, audiobook: audiobook) {
                    lastServedSegmentAudiobookId = audiobookId
                    return true
                }
            }
        } catch {
            logSync.error("📦 Failed to fetch queued segments: \(error.localizedDescription)")
        }
        return false
    }

    private func selectNextSegmentCandidate(from candidates: [NSManagedObject]) -> NSManagedObject? {
        guard !candidates.isEmpty else { return nil }
        guard let lastServedSegmentAudiobookId else { return candidates.first }

        // Candidates are sorted by priority ASC, segmentIndex ASC.
        // Only apply round-robin within the same priority band as the top candidate,
        // so a lower-priority segment from another audiobook never jumps ahead.
        let topPriority = (candidates.first?.value(forKeyPath: "watchSyncState.priority") as? Int32) ?? 0

        if let candidate = candidates.first(where: { segment in
            let priority = (segment.value(forKeyPath: "watchSyncState.priority") as? Int32) ?? 0
            guard priority == topPriority else { return false }
            guard let audiobook = segment.value(forKey: "audiobook") as? Audiobook,
                  let audiobookId = audiobook.id else {
                return true
            }
            return audiobookId != lastServedSegmentAudiobookId
        }) {
            return candidate
        }

        return candidates.first
    }

    func parseTransferIdentity(from metadata: [String: Any]) -> ParsedTransferMetadata {
        let transferUUID = metadata["transferUUID"] as? String
        let audiobookId = (metadata["audiobookId"] as? String).flatMap(UUID.init)
        let segmentId = (metadata["segmentId"] as? String).flatMap(UUID.init)
        let episodeId = (metadata["episodeId"] as? String).flatMap(UUID.init)
        let fileSize = (metadata["fileSize"] as? NSNumber)?.int64Value ?? (metadata["fileSize"] as? Int64)
        let title = metadata["title"] as? String
        let isEpisode = metadata["isEpisode"] as? Bool == true
        let isSegment = metadata["isSegment"] as? Bool == true

        let kind: ParsedTransferKind
        if segmentId != nil || isSegment {
            kind = .segment
        } else if episodeId != nil || isEpisode {
            kind = .episode
        } else if audiobookId != nil {
            kind = .audiobook
        } else {
            kind = .unknown
        }

        let identityKey: String?
        if let transferUUID {
            identityKey = "uuid:\(transferUUID)"
        } else if let segmentId {
            identityKey = "segment:\(segmentId.uuidString)"
        } else if let episodeId {
            identityKey = "episode:\(episodeId.uuidString)"
        } else if let audiobookId {
            let sizePart = fileSize.map(String.init) ?? "na"
            let titlePart = title ?? "na"
            identityKey = "audiobook:\(audiobookId.uuidString):\(sizePart):\(titlePart)"
        } else {
            identityKey = nil
        }

        return ParsedTransferMetadata(
            kind: kind,
            transferUUID: transferUUID,
            audiobookId: audiobookId,
            segmentId: segmentId,
            episodeId: episodeId,
            identityKey: identityKey
        )
    }

    // MARK: - Robust Completion Identity Resolution

    /// Resolve the identity of a completed file transfer without assuming metadata is present.
    ///
    /// Resolution order:
    /// 1. Metadata fast path — use existing parsing when metadata is complete.
    /// 2. Same-session active-transfer fallback — match the incoming `WCSessionFileTransfer`
    ///    object against `activeTransfers` by reference equality, then look up `lastTransferId`
    ///    to find the matching sync row.
    /// 3. File URL fallback for episodes — parse the episode UUID from the filename via
    ///    `episodeUUIDFromStoredPodcastPath` and confirm against active/pending sync rows.
    /// 4. File URL fallback for segments — canonical path match against active/pending segment rows.
    ///
    /// Returns `nil` when identity cannot be resolved safely; callers must log and skip
    /// state mutations in that case.
    private func resolveTransferIdentity(from transfer: WCSessionFileTransfer) -> ResolvedTransferIdentity? {
        let callbackURL = transfer.file.fileURL

        // --- Fast path: metadata present and complete ---
        let parsed = parseTransferIdentity(from: transfer.file.metadata ?? [:])
        switch parsed.kind {
        case .episode where parsed.episodeId != nil:
            return ResolvedTransferIdentity(
                kind: .episode, source: .metadata,
                transferUUID: parsed.transferUUID,
                episodeId: parsed.episodeId,
                segmentId: nil,
                audiobookId: parsed.audiobookId
            )
        case .segment where (parsed.segmentId != nil || parsed.audiobookId != nil):
            // audiobookId may already be known; if not, resolveAudiobookIdForSegment fills it in later
            return ResolvedTransferIdentity(
                kind: .segment, source: .metadata,
                transferUUID: parsed.transferUUID,
                episodeId: nil,
                segmentId: parsed.segmentId,
                audiobookId: parsed.audiobookId ?? parsed.segmentId.flatMap(resolveAudiobookIdForSegment)
            )
        case .audiobook where parsed.audiobookId != nil:
            return ResolvedTransferIdentity(
                kind: .audiobook, source: .metadata,
                transferUUID: parsed.transferUUID,
                episodeId: nil,
                segmentId: nil,
                audiobookId: parsed.audiobookId
            )
        default:
            break
        }

        logSync.warning("⚠️ COMPLETION-RESOLVE: metadata missing or incomplete (kind=\(String(describing: parsed.kind)), fileURL=\(callbackURL.lastPathComponent)) — trying fallbacks")

        // --- Fallback 1: same-session active transfer (reference equality) ---
        if let (transferUUID, _) = activeTransfers.first(where: { $0.value === transfer }) {
            // We know the transferUUID; find the sync row that holds it as lastTransferId.
            let context = PersistenceController.shared.viewContext

            // Episode path
            let epRequest = NSFetchRequest<Episode>(entityName: "Episode")
            epRequest.predicate = NSPredicate(
                format: "watchSyncState.state IN %@ AND watchSyncState.lastTransferId == %@",
                ["transferring", "awaitingConfirmation"], transferUUID
            )
            epRequest.fetchLimit = 1
            if let episode = try? context.fetch(epRequest).first, let episodeId = episode.id {
                logSync.info("✅ COMPLETION-RESOLVE: same-session fallback matched episode \(episodeId) via transferUUID=\(transferUUID)")
                return ResolvedTransferIdentity(
                    kind: .episode, source: .activeTransfer,
                    transferUUID: transferUUID,
                    episodeId: episodeId,
                    segmentId: nil,
                    audiobookId: nil
                )
            }

            // Segment path
            let segRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
            segRequest.predicate = NSPredicate(
                format: "watchSyncState.state IN %@ AND watchSyncState.lastTransferId == %@",
                ["transferring", "awaitingConfirmation"], transferUUID
            )
            segRequest.fetchLimit = 1
            if let segment = try? context.fetch(segRequest).first,
               let segmentId = segment.value(forKey: "id") as? UUID,
               let audiobook = segment.value(forKey: "audiobook") as? Audiobook,
               let audiobookId = audiobook.id {
                logSync.info("✅ COMPLETION-RESOLVE: same-session fallback matched segment \(segmentId) via transferUUID=\(transferUUID)")
                return ResolvedTransferIdentity(
                    kind: .segment, source: .activeTransfer,
                    transferUUID: transferUUID,
                    episodeId: nil,
                    segmentId: segmentId,
                    audiobookId: audiobookId
                )
            }
        }

        // --- Fallback 2: episode — UUID embedded in filename ---
        let canonicalCallback = callbackURL.standardizedFileURL.resolvingSymlinksInPath().path
        if let episodeId = StorageService.shared.episodeUUIDFromStoredPodcastPath(canonicalCallback) {
            let context = PersistenceController.shared.viewContext
            let request = NSFetchRequest<Episode>(entityName: "Episode")
            request.predicate = NSPredicate(
                format: "id == %@ AND watchSyncState.state IN %@",
                episodeId as CVarArg, ["transferring", "awaitingConfirmation"]
            )
            request.fetchLimit = 1
            if let episode = try? context.fetch(request).first,
               let storedPath = episode.localFileURL,
               let storedURL = StorageService.shared.existingPodcastFileURL(for: storedPath) {
                let canonicalStored = storedURL.standardizedFileURL.resolvingSymlinksInPath().path
                if canonicalCallback == canonicalStored {
                    logSync.info("✅ COMPLETION-RESOLVE: episode fileURL fallback matched \(episodeId)")
                    return ResolvedTransferIdentity(
                        kind: .episode, source: .fileURLEpisode,
                        transferUUID: nil,
                        episodeId: episodeId,
                        segmentId: nil,
                        audiobookId: nil
                    )
                }
            }
        }

        // --- Fallback 3: segment — canonical path match against active rows ---
        let segRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        segRequest.predicate = NSPredicate(
            format: "watchSyncState.state IN %@",
            ["transferring", "awaitingConfirmation"]
        )
        if let activeSegments = try? PersistenceController.shared.viewContext.fetch(segRequest) {
            for segment in activeSegments {
                guard let relativePath = segment.value(forKey: "fileRelativePath") as? String,
                      !relativePath.isEmpty,
                      let resolvedURL = StorageService.shared.resolveSegmentPath(relativePath) else { continue }
                let canonicalResolved = resolvedURL.standardizedFileURL.resolvingSymlinksInPath().path
                if canonicalCallback == canonicalResolved,
                   let segmentId = segment.value(forKey: "id") as? UUID,
                   let audiobook = segment.value(forKey: "audiobook") as? Audiobook,
                   let audiobookId = audiobook.id {
                    logSync.info("✅ COMPLETION-RESOLVE: segment fileURL fallback matched segment \(segmentId) audiobook \(audiobookId)")
                    return ResolvedTransferIdentity(
                        kind: .segment, source: .fileURLSegment,
                        transferUUID: nil,
                        episodeId: nil,
                        segmentId: segmentId,
                        audiobookId: audiobookId
                    )
                }
            }
        }

        // Could not resolve — log and let reconciliation handle it
        let errorDesc = "domain=unknown code=unknown"  // filled by caller
        logSync.warning("⚠️ COMPLETION-RESOLVE: unresolved completion — fileURL=\(callbackURL.lastPathComponent) metadataMissing=\(transfer.file.metadata == nil) \(errorDesc)")
        return nil
    }

    func effectiveTransferLoad() -> EffectiveTransferLoad {
        var localIdentities = Set<String>()
        for (transferId, transfer) in activeTransfers {
            let parsed = parseTransferIdentity(from: transfer.file.metadata ?? [:])
            localIdentities.insert(parsed.identityKey ?? "uuid:\(transferId)")
        }

        var outstandingIdentities = Set<String>()
        if let session {
            for transfer in session.outstandingFileTransfers {
                let parsed = parseTransferIdentity(from: transfer.file.metadata ?? [:])
                if let key = parsed.identityKey {
                    outstandingIdentities.insert(key)
                } else {
                    let fallback = transfer.file.fileURL.lastPathComponent
                    outstandingIdentities.insert("file:\(fallback)")
                }
            }
        }

        let union = localIdentities.union(outstandingIdentities)
        return EffectiveTransferLoad(
            localCount: localIdentities.count,
            outstandingCount: outstandingIdentities.count,
            activeUnionCount: union.count
        )
    }

    private func cleanupTransferForDidFinish(transfer: WCSessionFileTransfer, parsedIdentity: ParsedTransferMetadata) {
        if let transferUUID = parsedIdentity.transferUUID,
           activeTransfers[transferUUID] != nil {
            cleanupTransfer(transferId: transferUUID)
            return
        }

        if let localMatch = activeTransfers.first(where: { $0.value === transfer }) {
            cleanupTransfer(transferId: localMatch.key)
            return
        }

        if let localMatch = activeTransfers.first(where: { candidate in
            transferMatchesParsedIdentity(candidateTransfer: candidate.value, target: parsedIdentity)
        }) {
            cleanupTransfer(transferId: localMatch.key)
        }
    }

    private func transferMatchesParsedIdentity(
        candidateTransfer: WCSessionFileTransfer,
        target: ParsedTransferMetadata
    ) -> Bool {
        let candidate = parseTransferIdentity(from: candidateTransfer.file.metadata ?? [:])

        if let transferUUID = target.transferUUID,
           candidate.transferUUID == transferUUID {
            return true
        }

        if let segmentId = target.segmentId,
           candidate.segmentId == segmentId {
            return true
        }

        if let episodeId = target.episodeId,
           candidate.episodeId == episodeId {
            return true
        }

        if target.segmentId == nil,
           target.episodeId == nil,
           let audiobookId = target.audiobookId,
           candidate.audiobookId == audiobookId {
            return true
        }

        return candidate.identityKey != nil && candidate.identityKey == target.identityKey
    }

    func cancelOutstandingFileTransfers(where shouldCancel: ([String: Any]) -> Bool) {
        guard let session else { return }

        for transfer in session.outstandingFileTransfers {
            let metadata = transfer.file.metadata ?? [:]
            guard shouldCancel(metadata) else { continue }
            transfer.cancel()

            if let transferUUID = metadata["transferUUID"] as? String {
                cleanupTransfer(transferId: transferUUID)
            } else if let localMatch = activeTransfers.first(where: { $0.value === transfer }) {
                cleanupTransfer(transferId: localMatch.key)
            } else {
                let parsedOutstanding = parseTransferIdentity(from: metadata)
                if let localMatch = activeTransfers.first(where: { candidate in
                    transferMatchesParsedIdentity(candidateTransfer: candidate.value, target: parsedOutstanding)
                }) {
                cleanupTransfer(transferId: localMatch.key)
                }
            }
        }
    }

    // MARK: - Demand-Driven Timer Lifecycle

    /// True when any sync item is queued, transferring, awaiting confirmation, or has
    /// an outstanding WCSession file transfer — i.e., the health/watchdog timers have
    /// useful work to guard. Uses lightweight count queries (no object faulting).
    private var hasPendingTransferWork: Bool {
        if !activeTransfers.isEmpty { return true }
        if (session?.outstandingFileTransfers.count ?? 0) > 0 { return true }
        if queuedSegmentCount() > 0 || queuedEpisodeCount() > 0 { return true }
        if awaitingConfirmationCount() > 0 { return true }
        return false
    }

    /// Public accessor for drain-loop callers to check whether any items are queued.
    var hasQueuedTransferWork: Bool {
        queuedSegmentCount() > 0 || queuedEpisodeCount() > 0
    }

    /// Public accessor for drain-loop callers to check whether any transfers are in flight
    /// or awaiting confirmation.
    var hasOutstandingTransfers: Bool {
        !activeTransfers.isEmpty
            || (session?.outstandingFileTransfers.count ?? 0) > 0
            || awaitingConfirmationCount() > 0
    }

    /// True when any audiobook or episode is marked for Watch sync, regardless of current
    /// transfer state — covers content that was just marked (or is blocked behind a retry
    /// backoff/circuit breaker) and so wouldn't show up in `hasQueuedTransferWork` yet, but still
    /// needs the background pump to run so it gets picked up. Used to decide whether the
    /// background task has any reason to fire, independent of the podcast-sync preference (H5).
    var hasAnySyncMarkedContent: Bool {
        let context = PersistenceController.shared.viewContext

        let bookRequest = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        // Traverse the watchSyncState relationship — shouldSyncToWatch is a computed Swift
        // property, not a Core Data attribute, so it can't be used in an NSPredicate directly.
        bookRequest.predicate = NSPredicate(format: "watchSyncState.shouldSync == YES")
        bookRequest.fetchLimit = 1
        if let count = try? context.count(for: bookRequest), count > 0 { return true }

        let episodeRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        episodeRequest.predicate = NSPredicate(format: "shouldSync == YES")
        episodeRequest.fetchLimit = 1
        if let count = try? context.count(for: episodeRequest), count > 0 { return true }

        return false
    }

    /// Start or stop the transfer health monitor and confirmation watchdog based on
    /// whether there is any pending transfer work. Idempotent — safe to call from
    /// any lifecycle point (pump exit, enqueue, confirmation, startup).
    private func updateTimerLifecycleIfNeeded() {
        if hasPendingTransferWork {
            if transferHealthTimer == nil {
                startTransferHealthMonitor()
            }
            if confirmationWatchdogTimer == nil {
                startConfirmationWatchdog()
            }
        } else {
            if transferHealthTimer != nil {
                stopTransferHealthMonitor()
                logSync.info("📊 HEALTH MONITOR: Stopped (no pending transfer work)")
            }
            if confirmationWatchdogTimer != nil {
                stopConfirmationWatchdog()
                logSync.info("⏱️ CONFIRMATION WATCHDOG: Stopped (no pending transfer work)")
            }
        }
    }

    // MARK: - Periodic Transfer Health Monitor

    /// Start periodic monitoring of transfer health.
    /// Called by updateTimerLifecycleIfNeeded() when transfers are active.
    private func startTransferHealthMonitor() {
        stopTransferHealthMonitor()

        transferHealthTimer = Timer.scheduledTimer(withTimeInterval: transferHealthInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.performTransferHealthCheck()
            }
        }
        logSync.info("📊 HEALTH MONITOR: Started (interval=\(Int(self.transferHealthInterval))s, staleThreshold=\(Int(self.staleTransferThreshold))s)")
    }

    private func stopTransferHealthMonitor() {
        transferHealthTimer?.invalidate()
        transferHealthTimer = nil
    }

    private func triggerImmediateHealthCheckIfNeeded(reason: String) {
        let now = Date()
        guard now.timeIntervalSince(lastImmediateHealthCheckAt) >= immediateHealthCheckCooldown else { return }
        lastImmediateHealthCheckAt = now
        logSync.info("📊 HEALTH MONITOR: Immediate check requested (\(reason))")
        performTransferHealthCheck()
    }

    private func startConfirmationWatchdog() {
        stopConfirmationWatchdog()

        confirmationWatchdogTimer = Timer.scheduledTimer(withTimeInterval: confirmationWatchdogInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.performConfirmationWatchdogCheck()
            }
        }
        logSync.info("⏱️ CONFIRMATION WATCHDOG: Started (interval=\(Int(self.confirmationWatchdogInterval))s, timeout=\(Int(self.confirmationTimeoutThreshold))s)")
    }

    private func stopConfirmationWatchdog() {
        confirmationWatchdogTimer?.invalidate()
        confirmationWatchdogTimer = nil
    }

    /// Records that the Watch app is running now (see `lastWatchAppContactAt`).
    func noteWatchAppContact(at date: Date = Date()) {
        lastWatchAppContactAt = date
    }

    /// Whether an item delivered at `deliveredAt` and still awaiting confirmation should be
    /// re-sent: only once the timeout has passed *and* the Watch app has run long enough after
    /// the delivery to have handled the file. While the Watch app stays closed the delivered
    /// file waits on the Watch, so re-sending only stacks up copies. Reconnect inventory
    /// reconciliation still corrects files that were really lost.
    nonisolated static func shouldResetAwaitingConfirmation(
        deliveredAt: Date,
        now: Date,
        lastWatchAppContactAt: Date?,
        timeout: TimeInterval,
        contactGrace: TimeInterval = confirmationWatchContactGrace
    ) -> Bool {
        guard now.timeIntervalSince(deliveredAt) > timeout,
              let lastWatchAppContactAt else { return false }
        return lastWatchAppContactAt.timeIntervalSince(deliveredAt) >= contactGrace
    }

    private func performConfirmationWatchdogCheck() {
        let context = PersistenceController.shared.viewContext
        let now = Date()
        let watchContact = lastWatchAppContactAt
        let timeout = confirmationTimeoutThreshold
        let isTimedOut: (Date?) -> Bool = { updatedAt in
            guard let updatedAt else { return false }
            return Self.shouldResetAwaitingConfirmation(
                deliveredAt: updatedAt, now: now, lastWatchAppContactAt: watchContact, timeout: timeout
            )
        }
        var timeoutCount = 0

        let segmentRequest = NSFetchRequest<NSManagedObject>(entityName: "SegmentSyncState")
        segmentRequest.predicate = NSPredicate(format: "state == %@", "awaitingConfirmation")
        if let awaitingSegments = try? context.fetch(segmentRequest) {
            for syncState in awaitingSegments {
                guard isTimedOut(syncState.value(forKey: "updatedAt") as? Date) else { continue }
                if let lastTransferId = syncState.value(forKey: "lastTransferId") as? String,
                   let session,
                   session.outstandingFileTransfers.contains(where: {
                       ($0.file.metadata?["transferUUID"] as? String) == lastTransferId
                   }) {
                    logSync.debug("⏳ WATCHDOG: Skipping reset — transfer still in WCSession outstandingFileTransfers")
                    continue
                }
                syncState.setValue("queued", forKey: "state")
                syncState.setValue(0.0, forKey: "progress")
                syncState.setValue(nil, forKey: "lastError")
                syncState.setValue(0, forKey: "lastErrorCode")
                syncState.setValue(Date(), forKey: "updatedAt")
                timeoutCount += 1
            }
        }

        let episodeRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        episodeRequest.predicate = NSPredicate(format: "state == %@ AND shouldSync == YES", "awaitingConfirmation")
        if let awaitingEpisodes = try? context.fetch(episodeRequest) {
            for syncState in awaitingEpisodes {
                guard isTimedOut(syncState.updatedAt) else { continue }
                if let lastTransferId = syncState.lastTransferId,
                   let session,
                   session.outstandingFileTransfers.contains(where: {
                       ($0.file.metadata?["transferUUID"] as? String) == lastTransferId
                   }) {
                    logSync.debug("⏳ WATCHDOG: Skipping episode reset — transfer still in WCSession outstandingFileTransfers")
                    continue
                }
                syncState.state = "queued"
                syncState.progress = 0.0
                syncState.lastError = nil
                syncState.lastErrorCode = 0
                syncState.updatedAt = Date()
                timeoutCount += 1
            }
        }

        let audiobookRequest = NSFetchRequest<WatchSyncState>(entityName: "WatchSyncState")
        audiobookRequest.predicate = NSPredicate(format: "state == %@ AND shouldSync == YES", "awaitingConfirmation")
        if let awaitingAudiobooks = try? context.fetch(audiobookRequest) {
            for syncState in awaitingAudiobooks {
                guard isTimedOut(syncState.updatedAt) else { continue }
                syncState.state = SyncState.queued.rawValue
                syncState.progress = 0.0
                syncState.lastError = nil
                syncState.lastErrorCode = 0
                syncState.updatedAt = Date()
                timeoutCount += 1
            }
        }

        guard timeoutCount > 0 else { return }
        do {
            try context.save()
            logSync.warning("⏰ CONFIRMATION WATCHDOG: Reset \(timeoutCount) timed-out awaitingConfirmation item(s) to queued")
        } catch {
            logSync.error("❌ CONFIRMATION WATCHDOG: Failed to save timeout resets: \(error.localizedDescription)")
        }
        requestTransferPump(reason: "confirmationWatchdog")
    }

    /// Lightweight periodic check:
    /// 1. Detect outstanding transfers stuck at same progress for > staleTransferThreshold
    /// 2. Cancel stale transfers and kick the pump
    /// 3. Log diagnostic when pump is blocked
    private func performTransferHealthCheck() {
        guard let session else { return }

        let outstandingTransfers = session.outstandingFileTransfers
        let load = effectiveTransferLoad()

        // Only proceed when there's something worth checking
        guard load.activeUnionCount > 0 || !outstandingTransfers.isEmpty else { return }

        let now = Date()
        var staleCancelled = 0
        var currentSnapshotKeys = Set<String>()

        for transfer in outstandingTransfers {
            let parsed = parseTransferIdentity(from: transfer.file.metadata ?? [:])
            let key = parsed.identityKey ?? "file:\(transfer.file.fileURL.lastPathComponent)"
            currentSnapshotKeys.insert(key)

            let currentProgress = transfer.progress.fractionCompleted

            if let lastProgress = outstandingProgressSnapshot[key] {
                if abs(currentProgress - lastProgress) > 0.001 {
                    // Progress changed — update snapshot
                    outstandingProgressSnapshot[key] = currentProgress
                    outstandingProgressSnapshotTime[key] = now
                } else {
                    // Progress unchanged — check if stale
                    let lastChangeTime = outstandingProgressSnapshotTime[key] ?? now
                    let staleDuration = now.timeIntervalSince(lastChangeTime)

                    if staleDuration > staleTransferThreshold {
                        logSync.warning("🧹 HEALTH MONITOR: Stale outstanding transfer (no progress for \(Int(staleDuration))s): \(key) progress=\(String(format: "%.1f%%", currentProgress * 100))")
                        transfer.cancel()

                        if let transferUUID = parsed.transferUUID {
                            cleanupTransfer(transferId: transferUUID)
                        }
                        staleCancelled += 1
                    }
                }
            } else {
                // First time seeing this transfer — record baseline
                outstandingProgressSnapshot[key] = currentProgress
                outstandingProgressSnapshotTime[key] = now
            }
        }

        // Clean up snapshot entries for transfers that no longer exist
        let staleKeys = Set(outstandingProgressSnapshot.keys).subtracting(currentSnapshotKeys)
        for key in staleKeys {
            outstandingProgressSnapshot.removeValue(forKey: key)
            outstandingProgressSnapshotTime.removeValue(forKey: key)
        }

        if staleCancelled > 0 {
            logSync.warning("🧹 HEALTH MONITOR: Cancelled \(staleCancelled) stale transfer(s), kicking pump")
            requestTransferPump(reason: "healthMonitorStale")
        }

        // Diagnostic: if slots are full and items are queued, log it
        if load.activeUnionCount >= self.maxConcurrentTransfers {
            let queuedE = queuedEpisodeCount()
            let queuedS = queuedSegmentCount()
            if queuedE > 0 || queuedS > 0 {
                logSync.info("📊 HEALTH MONITOR: Pump blocked — activeUnion=\(load.activeUnionCount)/\(self.maxConcurrentTransfers), queued=\(queuedE)e+\(queuedS)s")
            }
        }
    }

    private func resolveAudiobookIdForSegment(_ segmentId: UUID) -> UUID? {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "id == %@", segmentId as CVarArg)
        request.fetchLimit = 1

        guard let segment = try? context.fetch(request).first,
              let audiobook = segment.value(forKey: "audiobook") as? Audiobook else {
            return nil
        }
        return audiobook.id
    }
    
    private func startSegmentTransfer(segment: NSManagedObject, audiobook: Audiobook) async -> Bool {
        guard let relative = segment.value(forKey: "fileRelativePath") as? String,
              !relative.isEmpty,
              let segmentId = segment.value(forKey: "id") as? UUID,
              let segmentIndex = segment.value(forKey: "segmentIndex") as? Int32 else {
            logSync.error("Invalid segment data for transfer")
            return false
        }

        // Resolve segment file path (checks both Application Support and Documents)
        guard let fileURL = StorageService.shared.resolveSegmentPath(relative) else {
            logSync.error("📦 ❌ SEGMENT FILE MISSING (index=\(segmentIndex)): \(relative)")
            logSync.error("   Searched both Application Support and Documents")
            updateSegmentSyncState(segment, state: "error", error: "Segment file not found")
            return false
        }
        logSync.info("📦 ✅ SEGMENT FILE FOUND: \(fileURL.path)")

        let segmentTitle = segment.value(forKey: "title") as? String ?? "Segment \(segmentIndex)"
        logSync.info("📦 SEGMENT START: Starting transfer for segment: \(segmentTitle)")

        // Validate audiobook id
        guard audiobook.id != nil else {
            logSync.error("Audiobook has no ID for segment transfer")
            updateSegmentSyncState(segment, state: "error", error: "Missing audiobook ID")
            return false
        }
        let audiobookId = audiobook.id!
        // Segment files should already be in app Documents after export; no security scope needed.
        // If the file is outside Documents, reuse the generic preparer to copy it into Documents.
        let transferFileURL: URL
        do {
            transferFileURL = try await prepareFileForTransfer(fileURL, for: audiobook)
            logSync.info("📦 ✅ SEGMENT FILE READY: \(transferFileURL.path)")
        } catch {
            let errorMsg = "Failed to prepare segment file for transfer: \(error.localizedDescription)"
            logSync.error("📦 ❌ \(errorMsg)")
            updateSegmentSyncState(segment, state: "error", error: errorMsg)
            return false
        }
        
        guard let session = session else {
            logSync.error("WCSession not available for segment transfer")
            updateSegmentSyncState(segment, state: "error", error: "WCSession not available")
            // Clean up security access on error
            cleanupSecurityScopedResource(for: audiobookId)
            return false
        }

        guard session.isWatchAppInstalled else {
            logSync.warning("📦 TRANSFER BLOCKED: Watch app not installed for audiobook \(audiobookId)")
            updateSegmentSyncState(
                segment,
                state: "error",
                error: WatchSyncUserMessage.watchAppNotInstalled,
                progress: 0.0,
                errorCode: 7006
            )
            return false
        }

        // Segment transferFile supports background delivery - no reachability check needed
        // WCSession will queue the segment if Watch is not immediately reachable
        logSync.info("📦 TRANSFER CHECK: WCSession available for segment transfer (background delivery if needed)")

        let fileSize = getFileSize(url: transferFileURL)
        var metadata: [String: Any] = [
            "audiobookId": audiobook.id?.uuidString ?? "",
            "segmentId": segmentId.uuidString,
            "segmentIndex": segmentIndex,
            "title": segmentTitle,
            "segmentTitle": segmentTitle,
            "audiobookTitle": audiobook.title ?? "",
            "author": audiobook.author ?? "",
            "duration": audiobook.duration,
            "fileSize": fileSize,
            "isSegment": true
        ]
        if let checksum = await ChecksumCache.shared.sha256Hex(of: transferFileURL) {
            metadata["checksum"] = checksum
            logSync.info("📦🔐 SEGMENT CHECKSUM: idx=\(segmentIndex) SHA256=\(checksum.prefix(16))…")
        } else {
            logSync.warning("⚠️ SEGMENT CHECKSUM: Failed to compute SHA256 for segment \(segmentIndex)")
        }

        // Ensure segment is in correct state before transferring
        if let syncState = segment.value(forKey: "watchSyncState") as? NSManagedObject {
            let currentState = syncState.value(forKey: "state") as? String ?? "idle"
            if currentState == "idle" {
                logSync.info("📦 SEGMENT FIX: Segment in idle state, transitioning to queued first")
                updateSegmentSyncState(segment, state: "queued")
            } else if currentState != "queued" {
                logSync.warning("⚠️ SEGMENT WARNING: Segment in unexpected state '\(currentState)' before transfer")
            }
        }
        
        updateSegmentSyncState(segment, state: "transferring", progress: 0.0)

        // Generate unique transfer ID for this segment transfer
        let transferUUID = UUID().uuidString
        metadata["transferUUID"] = transferUUID

        let transfer = session.transferFile(transferFileURL, metadata: metadata)

        // Notify Watch that this audiobook entered the sync queue
        if let audiobookID = audiobook.id {
            sendTransferQueuedMessage(audiobookId: audiobookID, title: audiobook.title)
        } else {
            logSync.warning("⚠️ SYNC: Skipping transfer-queued message for audiobook without persisted UUID: \(audiobook.title ?? "Unknown", privacy: .public)")
        }

        // Store in active transfers
        activeTransfers[transferUUID] = transfer

        // Persist transfer ID so restart-time reconciliation can use it (mirrors episode path)
        if let segSyncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState {
            segSyncState.lastTransferId = transferUUID
            do { try PersistenceController.shared.viewContext.save() } catch { logSync.error("Core Data save failed: \(error)") }
        }

        // session.transferFile always returns non-nil; failures arrive asynchronously via delegate
        setupSegmentProgressObservation(for: segment, audiobook: audiobook, transferId: transferUUID)
        logSync.info("📦 SEGMENT TRANSFER: Started for segment \(segmentIndex)")
        return true
    }
    
    private func setupSegmentProgressObservation(for segment: NSManagedObject, audiobook: Audiobook, transferId: String) {
        guard let transfer = activeTransfers[transferId] else { return }

        let segmentObjectID = segment.objectID
        let audiobookObjectID = audiobook.objectID

        let observer = transfer.progress.observe(\.fractionCompleted, options: [.new, .initial]) { [weak self] progress, change in
            guard let self = self, let newValue = change.newValue else { return }

            let now = Date().timeIntervalSince1970

            Task { @MainActor in
                // Throttle progress updates per-transfer (prevents cross-transfer suppression)
                let lastUpdate = self.lastProgressUpdate[transferId] ?? 0
                guard now - lastUpdate >= self.progressUpdateThrottle else { return }
                self.lastProgressUpdate[transferId] = now

                let context = PersistenceController.shared.viewContext
                guard let seg = try? context.existingObject(with: segmentObjectID),
                      let book = try? context.existingObject(with: audiobookObjectID) as? Audiobook else { return }
                self.handleSegmentProgressUpdate(segment: seg, audiobook: book, progress: newValue)
            }
        }

        // Store the observer in our dictionary
        progressObservers[transferId] = observer
    }
    
    private func handleSegmentProgressUpdate(segment: NSManagedObject, audiobook: Audiobook, progress: Double) {
        updateSegmentSyncState(segment, progress: progress)

        // Audiobook state is automatically synced from segments in updateSegmentSyncState
        // No need for conditional updates or manual progress calculation

        if let segmentId = segment.value(forKey: "id") as? UUID {
            let aggregate = aggregateSegmentSyncProgress(for: audiobook)
            let segmentIndex = (segment.value(forKey: "segmentIndex") as? Int32).map(Int.init)
            // Only send progress update if it's a significant change (>10%) or completion
            let transferKey = segmentId.uuidString
            let lastProgress = lastReportedProgress[transferKey] ?? 0.0
            let progressDelta = abs(progress - lastProgress)

            // Send if: significant change (>10%), or completion (100%), or first update (0%)
            if progressDelta >= progressReportThreshold || progress >= 1.0 || lastProgress == 0.0 {
                sendSegmentProgressMessage(
                    audiobookId: audiobook.id,
                    segmentId: segmentId,
                    progress: progress,
                    bookProgress: aggregate.progress,
                    segmentIndex: segmentIndex,
                    completedSegments: aggregate.completed,
                    totalSegments: aggregate.total
                )
                lastReportedProgress[transferKey] = progress

                // Clean up tracking when complete
                if progress >= 1.0 {
                    lastReportedProgress.removeValue(forKey: transferKey)
                }
            }
        }
    }

    private func aggregateSegmentSyncProgress(for audiobook: Audiobook) -> (progress: Double, completed: Int, total: Int) {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "audiobook == %@ AND watchSyncState.shouldSync == YES", audiobook)

        do {
            let segments = try context.fetch(request)
            guard !segments.isEmpty else { return (progress: 0, completed: 0, total: 0) }

            var completed = 0
            var accumulated = 0.0
            for segment in segments {
                let syncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState
                let state = syncState?.state ?? "idle"
                let segmentProgress: Double
                switch state {
                case "completed":
                    segmentProgress = 1.0
                    completed += 1
                case "awaitingConfirmation":
                    segmentProgress = 1.0
                case "transferring":
                    segmentProgress = max(0.0, min(1.0, syncState?.progress ?? 0.0))
                default:
                    segmentProgress = 0.0
                }
                accumulated += segmentProgress
            }

            return (
                progress: max(0.0, min(1.0, accumulated / Double(segments.count))),
                completed: completed,
                total: segments.count
            )
        } catch {
            logSync.error("Failed to aggregate segment sync progress: \(error.localizedDescription)")
            return (progress: 0, completed: 0, total: 0)
        }
    }
    
    private func checkAllSegmentsComplete(audiobook: Audiobook) async -> Bool {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "audiobook == %@ AND watchSyncState.shouldSync == YES", audiobook)
        
        do {
            let segments = try context.fetch(request)
            return segments.allSatisfy { segment in
                let syncState = segment.value(forKey: "watchSyncState") as? NSManagedObject
                let state = syncState?.value(forKey: "state") as? String
                return state == "completed"
            }
        } catch {
            logSync.error("Failed to check segment completion: \(error.localizedDescription)")
            return false
        }
    }
    
    private func updateSegmentSyncState(
        _ segment: NSManagedObject,
        state: String? = nil,
        error: String? = nil,
        progress: Double? = nil,
        errorCode: Int32? = nil,
        clearTransferId: Bool = false
    ) {
        let context = PersistenceController.shared.viewContext

        // viewContext is a main-queue context and we're @MainActor — direct access is safe
        if let syncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState {
            if let newState = state {
                // Validate state transition for segments
                let currentState = syncState.state ?? "idle"
                guard Self.validateStateTransition(from: currentState, to: newState) else {
                    self.logSync.error("❌ Invalid segment state transition: \(currentState) -> \(newState)")
                    return
                }
                syncState.state = newState
            }
            if let error = error {
                syncState.lastError = error
                syncState.lastErrorCode = errorCode ?? -1
            } else {
                syncState.lastError = nil
                syncState.lastErrorCode = 0
            }
            if let progress = progress {
                syncState.progress = progress
            }
            syncState.updatedAt = Date()

            // Clear lastTransferId when transitioning to a terminal state
            if clearTransferId || state == "completed" || state == "error" || state == "idle" {
                syncState.lastTransferId = nil
            }

            if state == "queued" || state == "error" {
                if let segmentId = segment.value(forKey: "id") as? UUID {
                    lastReportedProgress.removeValue(forKey: segmentId.uuidString)
                }
            }

            do {
                try context.save()

                // CRITICAL: Sync audiobook state from segments after any segment state change
                if let audiobook = segment.value(forKey: "audiobook") as? Audiobook {
                    if let audiobookId = audiobook.id,
                       let terminalState = state?.lowercased(),
                       ["idle", "completed", "error"].contains(terminalState) {
                        self.clearSegmentManifestFingerprint(for: audiobookId)
                    }
                    self.syncAudiobookStateFromSegments(audiobook)
                }
            } catch {
                self.logSync.error("Failed to save segment sync state: \(error.localizedDescription)")
            }
        }
    }

    /// Exponential backoff schedule for retryable segment/episode transfer failures: 30s, 2m,
    /// 10m, then give up (matches the audit's recommended C3 fix — retryable errors get a
    /// bounded number of automatic retries before becoming a terminal, user-visible error).
    private static let segmentRetryBackoffSeconds: [TimeInterval] = [30, 120, 600]

    /// On a retryable segment transfer failure, record the failure but stay retryable: bump
    /// `retryCount`, stash `error` for display, and schedule an automatic re-queue after the
    /// matching backoff delay. Once retries are exhausted (or the error isn't retryable), the
    /// caller should fall back to a plain terminal `error` update instead.
    ///
    /// Mirrors `PodcastDownloadManager`'s failed/nextAutoRetryAt/retryCount pattern: state stays
    /// `error` (not `queued`) until the delay elapses, so `ensurePreferredSyncsAreQueued`'s
    /// `state != 'error'` filter doesn't pick it up early — the scheduled block below is what
    /// actually re-queues it once the backoff has passed.
    private func scheduleSegmentRetry(segmentId: UUID, audiobookId: UUID, errorMessage: String, errorCode: Int) -> Bool {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "id == %@", segmentId as CVarArg)
        request.fetchLimit = 1

        guard let segment = try? context.fetch(request).first,
              let syncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState else {
            return false
        }

        let attempt = Int(syncState.retryCount)
        guard attempt < Self.segmentRetryBackoffSeconds.count else { return false }

        let delay = Self.segmentRetryBackoffSeconds[attempt]
        syncState.retryCount += 1
        syncState.nextAutoRetryAt = Date().addingTimeInterval(delay)
        updateSegmentSyncState(segment, state: "error", error: errorMessage, errorCode: Int32(errorCode))

        logSync.warning("🔁 SEGMENT RETRY: scheduling retry \(syncState.retryCount)/\(Self.segmentRetryBackoffSeconds.count) for segment \(segmentId) in \(Int(delay))s")

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let context = PersistenceController.shared.viewContext
            let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
            request.predicate = NSPredicate(format: "id == %@", segmentId as CVarArg)
            request.fetchLimit = 1
            guard let segment = try? context.fetch(request).first,
                  let syncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState,
                  syncState.state?.lowercased() == "error",
                  syncState.shouldSync else { return }

            self.updateSegmentSyncState(segment, state: "queued", clearTransferId: true)
            self.requestTransferPump(reason: "segmentAutoRetry")
        }

        return true
    }

    /// Reset retry bookkeeping once a segment succeeds so a later unrelated failure starts a
    /// fresh backoff sequence instead of continuing a stale count.
    private func resetSegmentRetryState(_ segment: NSManagedObject) {
        if let syncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState {
            syncState.retryCount = 0
            syncState.nextAutoRetryAt = nil
        }
    }

    /// Clear the pending-retry marker when a segment reaches a *terminal* error (retries
    /// exhausted or non-retryable failure). Unlike `resetSegmentRetryState`, this preserves
    /// `retryCount` so diagnostics still reflect that the item was exhausted — it only clears
    /// `nextAutoRetryAt` so `sweepExpiredRetryStates` stops matching (and re-queuing) it. (R1)
    private func clearSegmentRetryBookkeeping(_ segment: NSManagedObject) {
        if let syncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState {
            syncState.nextAutoRetryAt = nil
        }
    }

    /// Durability safety net for `scheduleSegmentRetry` / `scheduleEpisodeRetry`: if the app
    /// was killed or backgrounded during the in-memory `DispatchQueue.main.asyncAfter` backoff
    /// window, the scheduled re-queue block never fires and the item is stranded in `error`
    /// forever. This sweep finds `error`-state sync entities whose `nextAutoRetryAt` has
    /// passed and re-queues them so the pump picks them up on the next cycle.
    ///
    /// Mirrors `PodcastDownloadManager`'s `nextAutoRetryAt <= now` readiness check pattern.
    /// Called at the start of `ensurePreferredSyncsAreQueued` (which runs during startup and
    /// every pump cycle), so stranded retries are recovered without a separate timer.
    private func sweepExpiredRetryStates() {
        let context = PersistenceController.shared.viewContext
        let now = Date()
        var sweptAny = false

        // --- Segments ---
        let segRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        segRequest.predicate = NSPredicate(
            format: "watchSyncState.state == 'error' AND watchSyncState.nextAutoRetryAt != nil AND watchSyncState.nextAutoRetryAt <= %@",
            now as NSDate
        )
        if let segments = try? context.fetch(segRequest) {
            for segment in segments {
                guard let syncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState,
                      syncState.shouldSync else { continue }
                logSync.info("🔁 RETRY SWEEP: re-queued segment (retryCount=\(syncState.retryCount)) whose backoff expired")
                updateSegmentSyncState(segment, state: "queued", clearTransferId: true)
                sweptAny = true
            }
        }

        // --- Episodes ---
        let epRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        epRequest.predicate = NSPredicate(
            format: "state == 'error' AND nextAutoRetryAt != nil AND nextAutoRetryAt <= %@",
            now as NSDate
        )
        if let epStates = try? context.fetch(epRequest), !epStates.isEmpty {
            for syncState in epStates {
                guard syncState.shouldSync else { continue }
                syncState.state = "queued"
                syncState.updatedAt = now
                sweptAny = true
                logSync.info("🔁 RETRY SWEEP: re-queued episode (retryCount=\(syncState.retryCount)) whose backoff expired")
            }
            do { try context.save() } catch {
                logSync.error("🔁 ❌ RETRY SWEEP: save failed, re-queues lost until next sweep: \(error.localizedDescription)")
            }
        }

        if sweptAny {
            requestTransferPump(reason: "retrySweep")
        }
    }

    private func updateSegmentSyncStateById(
        _ segmentId: UUID,
        state: String? = nil,
        error: String? = nil,
        progress: Double? = nil,
        errorCode: Int32? = nil
    ) {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "id == %@", segmentId as CVarArg)
        request.fetchLimit = 1

        // viewContext is a main-queue context and we're @MainActor, so no context.perform needed
        do {
            if let segment = try context.fetch(request).first {
                self.updateSegmentSyncState(segment, state: state, error: error, progress: progress, errorCode: errorCode)
            }
        } catch {
            self.logSync.error("Failed to find segment for state update: \(error.localizedDescription)")
        }
    }

    func deletePhoneSideSegmentFiles(
        for audiobook: Audiobook,
        context: NSManagedObjectContext? = nil
    ) {
        let context = context ?? PersistenceController.shared.viewContext
        let request: NSFetchRequest<AudiobookSegment> = AudiobookSegment.fetchRequest()
        request.predicate = NSPredicate(format: "audiobook == %@", audiobook)
        guard let segments = try? context.fetch(request) else { return }
        for segment in segments {
            if let fileURL = segment.fileURL,
               FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
                logSync.info("🗑️ Batch-deleted phone-side segment: \(fileURL.lastPathComponent)")
            }
        }
    }
    
    // MARK: - State Reconciliation
    
    private func performStateReconciliation() async {
        logSync.info("🔄 RECONCILIATION: Starting comprehensive state reconciliation")

        let context = PersistenceController.shared.viewContext

        // Phase 0.5: Reverse reconciliation — cancel orphaned outstanding transfers
        // Forward checks (Phase 1+) ask "does this DB record have a matching WCSession transfer?"
        // This reverse check asks "does this WCSession transfer have a matching DB record?"
        // Must run BEFORE forward checks so freed slots are available for the pump.
        let cancelledOrphans = cancelOrphanedOutstandingTransfers(reason: "reconciliation")
        if cancelledOrphans > 0 {
            logSync.warning("🧹 RECONCILIATION Phase 0.5: Cancelled \(cancelledOrphans) orphaned outstanding transfer(s)")
        }

        // Phase 1: Check for stuck transfers (audiobook-level)
        await checkForStuckTransfers(context: context)

        // Phase 1.5: Check for stuck segment transfers
        await checkForStuckSegmentTransfers(context: context)

        // Phase 1.75: Check for stuck episode transfers
        await checkForStuckEpisodeTransfers(context: context)

        // Phase 1.9: Recover/resolve stale preparingSegments states
        await checkForStaleSegmentationPreparations(context: context)

        // Phase 2: Verify segment states vs Watch inventory
        await verifySegmentStatesWithWatch(context: context)

        // Phase 3: Process the queue
        requestTransferPump(reason: "stateReconciliation")

        logSync.info("✅ RECONCILIATION: State reconciliation completed")
    }

    private func checkForStuckTransfers(context: NSManagedObjectContext) async {
        let request = NSFetchRequest<NSManagedObject>(entityName: "WatchSyncState")
        request.predicate = NSPredicate(format: "state == %@", "transferring")

        do {
            let stuckTransfers = try context.fetch(request)
            logSync.info("🔍 RECONCILIATION: Found \(stuckTransfers.count) potentially stuck transfers")

            let now = Date()

            for syncState in stuckTransfers {
                guard let audiobook = syncState.value(forKey: "audiobook") as? Audiobook,
                      let audiobookId = audiobook.id else { continue }

                // Time gate: skip if the state was updated recently — it's not stuck, it just started.
                // Use the same stale threshold as segment transfers (900s).
                if let updatedAt = syncState.value(forKey: "updatedAt") as? Date,
                   now.timeIntervalSince(updatedAt) < staleSegmentTransferThreshold {
                    logSync.info("📦 RECONCILIATION: Audiobook transfer is recent (\(Int(now.timeIntervalSince(updatedAt)))s old), not stuck — skipping: \(audiobook.title ?? "Unknown")")
                    continue
                }

                // Active-transfer guard: skip if any segment transfer for this audiobook is
                // actively tracked in activeTransfers or outstandingFileTransfers. This protects
                // audiobooks whose segment transfers are genuinely in flight.
                let audiobookIdString = audiobookId.uuidString
                let hasActiveSegmentTransfer = activeTransfers.values.contains { transfer in
                    (transfer.file.metadata?["audiobookId"] as? String) == audiobookIdString
                } || (session?.outstandingFileTransfers.contains { transfer in
                    (transfer.file.metadata?["audiobookId"] as? String) == audiobookIdString
                } ?? false)

                if hasActiveSegmentTransfer {
                    logSync.info("📦 RECONCILIATION: Audiobook has active segment transfer(s), not stuck — skipping: \(audiobook.title ?? "Unknown")")
                    continue
                }

                logSync.info("🔄 RECONCILIATION: Resetting stuck transfer to queued: \(audiobook.title ?? "Unknown")")
                updateSyncState(.queued, for: audiobook)
            }
        } catch {
            logSync.error("❌ RECONCILIATION: Failed to check for stuck transfers: \(error.localizedDescription)")
        }
    }

    private func checkForStuckSegmentTransfers(context: NSManagedObjectContext) async {
        // Fetch all segment sync states in "transferring"
        let request = NSFetchRequest<SegmentSyncState>(entityName: "SegmentSyncState")
        request.predicate = NSPredicate(format: "state == %@", "transferring")

        do {
            let stuckSegments = try context.fetch(request)
            logSync.info("🔍 RECONCILIATION: Found \(stuckSegments.count) potentially stuck segment transfers")

            var segmentsToReset: [NSManagedObject] = []
            let now = Date()

            for segSyncState in stuckSegments {
                // Verify no active WCSessionFileTransfer exists for this segment
                if let segment = segSyncState.value(forKey: "segment") as? NSManagedObject,
                   let segmentId = segment.value(forKey: "id") as? UUID {
                    let segmentIdString = segmentId.uuidString

                    let localTransferIds: [String] = activeTransfers.compactMap { (entry: (key: String, value: WCSessionFileTransfer)) -> String? in
                        let transferId = entry.key
                        let transfer = entry.value
                        guard let metadata = transfer.file.metadata,
                              (metadata["segmentId"] as? String) == segmentIdString else { return nil }
                        return transferId
                    }
                    let outstandingTransfers = session?.outstandingFileTransfers.filter { transfer in
                        guard let metadata = transfer.file.metadata else { return false }
                        return (metadata["segmentId"] as? String) == segmentIdString
                    } ?? []
                    let transferExists = !localTransferIds.isEmpty || !outstandingTransfers.isEmpty
                    // A cross-session orphan has an outstanding WCSession transfer but no local
                    // activeTransfers entry — it started in a previous app session and can never
                    // complete via didFinishFileTransfer in this session.
                    let isCrossSessionOrphan = localTransferIds.isEmpty && !outstandingTransfers.isEmpty

                    let isStaleByTime: Bool
                    if let updatedAt = segSyncState.value(forKey: "updatedAt") as? Date {
                        isStaleByTime = now.timeIntervalSince(updatedAt) > staleSegmentTransferThreshold
                    } else {
                        isStaleByTime = true
                    }

                    if isStaleByTime || isCrossSessionOrphan {
                        let duration = (segSyncState.value(forKey: "updatedAt") as? Date).map { Int(now.timeIntervalSince($0)) } ?? -1
                        if isCrossSessionOrphan {
                            logSync.warning("🔄 RECONCILIATION: Segment has outstanding transfer but no local tracking — cross-session orphan, cancelling (segmentId: \(segmentIdString))")
                        } else {
                            logSync.warning("⏰ RECONCILIATION: Segment stuck in transferring for \(duration)s (>\(Int(self.staleSegmentTransferThreshold))s threshold), force-resetting (segmentId: \(segmentIdString))")
                        }

                        for transferId in localTransferIds {
                            if let transfer = activeTransfers[transferId] {
                                transfer.cancel()
                            }
                            cleanupTransfer(transferId: transferId)
                        }
                        for transfer in outstandingTransfers {
                            transfer.cancel()
                        }

                        logSync.info("🔄 RECONCILIATION: Resetting stale segment transfer to queued (segmentId: \(segmentIdString))")
                        segSyncState.setValue("queued", forKey: "state")
                        segSyncState.setValue(0.0, forKey: "progress")
                        segSyncState.setValue(Date(), forKey: "updatedAt")
                        segSyncState.setValue(nil, forKey: "lastError")
                        segSyncState.setValue(0, forKey: "lastErrorCode")
                        segmentsToReset.append(segSyncState)
                    } else if !transferExists {
                        logSync.info("🔄 RECONCILIATION: Resetting stuck segment transfer to queued (segmentId: \(segmentId))")
                        segSyncState.setValue("queued", forKey: "state")
                        segSyncState.setValue(0.0, forKey: "progress")
                        segSyncState.setValue(Date(), forKey: "updatedAt")
                        segSyncState.setValue(nil, forKey: "lastError")
                        segSyncState.setValue(0, forKey: "lastErrorCode")
                        segmentsToReset.append(segSyncState)
                    } else {
                        logSync.info("📦 RECONCILIATION: Segment transfer still active, keeping transferring state (segmentId: \(segmentId))")
                    }
                }
            }

            if !segmentsToReset.isEmpty {
                do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }

                requestTransferPump(reason: "reconcileStuckSegments")
            }
        } catch {
            logSync.error("❌ RECONCILIATION: Failed to check for stuck segment transfers: \(error.localizedDescription)")
        }
    }

    private func checkForStaleSegmentationPreparations(context: NSManagedObjectContext) async {
        let request = NSFetchRequest<WatchSyncState>(entityName: "WatchSyncState")
        request.predicate = NSPredicate(format: "state == %@ AND shouldSync == YES", SyncState.preparingSegments.rawValue)

        do {
            let preparingStates = try context.fetch(request)
            guard !preparingStates.isEmpty else { return }

            var updatedCount = 0
            for state in preparingStates {
                guard let audiobook = state.audiobook, let audiobookId = audiobook.id else { continue }

                let isActive = segmentationRepairInFlight.contains(audiobookId) ||
                    (hasSegmentationRepairMarker(for: audiobookId) && !isSegmentationRepairStale(for: audiobookId))
                if isActive {
                    continue
                }

                if hasSegmentationRepairMarker(for: audiobookId) && isSegmentationRepairStale(for: audiobookId) {
                    clearSegmentationRepairMarker(for: audiobookId)
                }

                state.state = SyncState.error.rawValue
                state.lastError = "Segment preparation was interrupted. Tap to retry Watch sync."
                state.lastErrorCode = 0
                state.updatedAt = Date()
                updatedCount += 1
            }

            if updatedCount > 0 {
                try context.save()
                logSync.warning("⚠️ RECONCILIATION: Marked \(updatedCount) stale preparingSegments state(s) as error")
            }
        } catch {
            logSync.error("❌ RECONCILIATION: Failed stale preparingSegments check: \(error.localizedDescription)")
        }
    }

    private func checkForStuckEpisodeTransfers(context: NSManagedObjectContext) async {
        let request = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        request.predicate = NSPredicate(format: "state == %@ AND shouldSync == YES", "transferring")

        do {
            let stuckEpisodeStates = try context.fetch(request)
            logSync.info("🔍 RECONCILIATION: Found \(stuckEpisodeStates.count) potentially stuck episode transfers")

            let now = Date()
            var resetCount = 0
            for syncState in stuckEpisodeStates {
                guard let episode = syncState.episode, let episodeId = episode.id else { continue }
                let episodeIdString = episodeId.uuidString

                // Check if a matching WCSession transfer still exists
                let matchingOutstandingTransfer = session?.outstandingFileTransfers.first(where: { transfer in
                    guard let metadata = transfer.file.metadata else { return false }
                    return (metadata["episodeId"] as? String) == episodeIdString
                })
                let transferExistsLocally = activeTransfers.values.contains { transfer in
                    guard let metadata = transfer.file.metadata else { return false }
                    return (metadata["episodeId"] as? String) == episodeIdString
                }

                // Time-based override: if the episode has been stuck in "transferring" longer
                // than staleEpisodeTransferThreshold, treat it as stuck regardless of outstanding transfers.
                // This catches cross-session transfers (previous app session died mid-transfer)
                // that WCSession still holds but will never complete cleanly in this session.
                let isStaleByTime: Bool
                if let updatedAt = syncState.updatedAt {
                    isStaleByTime = now.timeIntervalSince(updatedAt) > staleEpisodeTransferThreshold
                } else {
                    isStaleByTime = true  // No timestamp = always stale
                }

                // A cross-session orphan has an outstanding WCSession transfer but no local
                // activeTransfers entry — it started in a previous app session and can never
                // complete via didFinishFileTransfer in this session.
                let isCrossSessionOrphan = !transferExistsLocally && matchingOutstandingTransfer != nil

                let shouldReset: Bool
                if isStaleByTime && matchingOutstandingTransfer != nil {
                    // Stale by time AND has an outstanding transfer — cancel the transfer and reset
                    let duration = syncState.updatedAt.map { Int(now.timeIntervalSince($0)) } ?? -1
                    logSync.warning("⏰ RECONCILIATION: Episode stuck in transferring for \(duration)s (>\(Int(self.staleEpisodeTransferThreshold))s threshold), force-resetting: \(episode.title ?? episodeIdString)")
                    matchingOutstandingTransfer?.cancel()
                    shouldReset = true
                } else if isCrossSessionOrphan {
                    // Outstanding WCSession transfer but no local tracking — cross-session orphan
                    logSync.warning("🔄 RECONCILIATION: Episode has outstanding transfer but no local tracking — cross-session orphan, cancelling: \(episode.title ?? episodeIdString)")
                    matchingOutstandingTransfer?.cancel()
                    shouldReset = true
                } else if !transferExistsLocally && matchingOutstandingTransfer == nil {
                    // No transfer anywhere — definitely stuck
                    shouldReset = true
                } else {
                    shouldReset = false
                }

                if shouldReset {
                    syncState.state = "queued"
                    syncState.progress = 0.0
                    syncState.lastError = nil
                    syncState.lastErrorCode = 0
                    syncState.updatedAt = Date()
                    resetCount += 1
                }
            }

            if resetCount > 0 {
                do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
                logSync.info("🔄 RECONCILIATION: Reset \(resetCount) stuck episode transfer(s) to queued")
            }
        } catch {
            logSync.error("❌ RECONCILIATION: Failed to check stuck episodes: \(error.localizedDescription)")
        }
    }

    private func verifySegmentStatesWithWatch(context: NSManagedObjectContext) async {
        logSync.info("🔍 RECONCILIATION: Requesting Watch file inventory for verification")

        // Request Watch inventory
        guard let session = session, session.isReachable else {
            logSync.info("⚠️ RECONCILIATION: Watch not reachable, skipping inventory verification")
            return
        }

        guard session.isWatchAppInstalled else {
            logSync.debug("ℹ️ RECONCILIATION: Watch app not installed, skipping inventory verification")
            return
        }

        await withCheckedContinuation { continuation in
            let message: [String: Any] = [
                "action": "requestFileInventory",
                "timestamp": Date().timeIntervalSince1970,
                "source": "reconciliation"
            ]

            session.sendMessage(message, replyHandler: { [weak self] reply in
                Task { @MainActor in
                    await self?.processWatchInventoryReply(reply: reply, context: context)
                    continuation.resume()
                }
            }, errorHandler: { [weak self] error in
                self?.logSync.warning("⚠️ RECONCILIATION: Failed to get Watch inventory: \(error.localizedDescription)")
                continuation.resume()
            })
        }
    }

    private func watchInventoryEntry(_ entry: [String: Any]?, matches segment: NSManagedObject) async -> Bool {
        guard let entry else { return false }

        if let expectedSize = segment.value(forKey: "fileSize") as? Int64,
           expectedSize > 0,
           let watchSize = int64Value(from: entry["fileSize"]),
           watchSize != expectedSize {
            return false
        }

        let expectedSegmentId = (segment.value(forKey: "id") as? UUID)?.uuidString
        if let watchSegmentId = entry["segmentId"] as? String,
           !watchSegmentId.isEmpty,
           let expectedSegmentId,
           watchSegmentId != expectedSegmentId {
            return false
        }

        guard let expectedChecksum = await checksumForSegmentFile(segment), !expectedChecksum.isEmpty else {
            return true
        }

        guard let watchChecksum = entry["checksum"] as? String, !watchChecksum.isEmpty else {
            // Verification is off in production (WATCH_INGEST_CHECKSUM env var is never set
            // for real users), so the Watch records no checksum — this is the normal case,
            // not an anomaly. Size + segmentId already matched above, so treat this as a
            // size-only identity match (mirrors segmentIdentityCheck's .grandfatheredNoIdentity
            // on the watch side). Returning false here would re-transfer every completed
            // segment on every reconcile — an infinite re-transfer loop affecting 100% of
            // real users.
            return true
        }

        if watchChecksum.lowercased() != expectedChecksum.lowercased() {
            logSync.warning("⚠️ RECONCILIATION: Watch segment checksum mismatch; treating as stale")
            return false
        }

        return true
    }

    private func int64Value(from value: Any?) -> Int64? {
        if let value = value as? Int64 { return value }
        if let value = value as? Int { return Int64(value) }
        if let value = value as? NSNumber { return value.int64Value }
        return nil
    }

    private func processWatchInventoryReply(
        reply: [String: Any],
        context: NSManagedObjectContext,
        performSegmentRegeneration: Bool = true
    ) async {
        guard let segmentFiles = reply["segmentFiles"] as? [[String: Any]] else {
            logSync.warning("⚠️ RECONCILIATION: Invalid Watch inventory response")
            return
        }

        logSync.info("📊 RECONCILIATION: Watch reports \(segmentFiles.count) segment files")

        // Build map of Watch files by audiobook ID and segment index. Presence alone is
        // not enough: regenerated segments reuse the same filename, so identity metadata
        // must match when it is available.
        var watchFileMap: [String: [Int: [String: Any]]] = [:]
        for fileInfo in segmentFiles {
            guard let audiobookId = fileInfo["audiobookId"] as? String,
                  let segmentIndex = fileInfo["segmentIndex"] as? Int else { continue }

            if watchFileMap[audiobookId] == nil {
                watchFileMap[audiobookId] = [:]
            }
            watchFileMap[audiobookId]?[segmentIndex] = fileInfo
        }

        // Check iPhone's segment states against Watch reality
        let segmentRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        segmentRequest.relationshipKeyPathsForPrefetching = ["audiobook", "watchSyncState"]

        do {
            let allSegments = try context.fetch(segmentRequest)
            var correctionCount = 0
            var regenerationAudiobooks: [NSManagedObjectID: Audiobook] = [:]

            for segment in allSegments {
                guard let audiobook = segment.value(forKey: "audiobook") as? Audiobook,
                      let audiobookId = audiobook.id,
                      let segmentIndex = segment.value(forKey: "segmentIndex") as? Int32,
                      let syncState = segment.value(forKey: "watchSyncState") as? SegmentSyncState else { continue }

                let currentState = syncState.state
                let segmentIndexInt = Int(segmentIndex)
                let audiobookIdString = audiobookId.uuidString
                let title = audiobook.title ?? "Unknown"
                let shouldStillSync = syncState.shouldSync && audiobook.shouldSyncToWatch

                let watchEntry = watchFileMap[audiobookIdString]?[segmentIndexInt]
                let watchHasFile = await watchInventoryEntry(watchEntry, matches: segment)

                // Correct discrepancies
                if watchHasFile && currentState != "completed" {
                    logSync.info("✅ RECONCILIATION: action=completed title=\"\(title)\" audiobookId=\(audiobookIdString) segmentIndex=\(segmentIndexInt) reason=watch_has_file")
                    updateSegmentSyncState(segment, state: "completed", progress: 1.0)
                    correctionCount += 1
                } else if !watchHasFile && currentState == "completed" {
                    // Use the same path resolution as the pump: fileRelativePath via
                    // StorageService.resolveSegmentPath() (checks Application Support + Documents),
                    // then fall back to the absolute fileURL.  Using fileURL alone produces false
                    // "source gone" errors after app restart when the container path shifts.
                    let relativePath = segment.value(forKey: "fileRelativePath") as? String
                    let sourceExists: Bool
                    if let relativePath, !relativePath.isEmpty,
                       StorageService.shared.resolveSegmentPath(relativePath) != nil {
                        sourceExists = true
                    } else if let fileURL = segment.value(forKey: "fileURL") as? URL,
                              FileManager.default.fileExists(atPath: fileURL.path) {
                        sourceExists = true
                    } else {
                        sourceExists = false
                    }
                    if !shouldStillSync {
                        syncState.onWatch = false
                        logSync.info("📊 RECONCILIATION: action=idle title=\"\(title)\" audiobookId=\(audiobookIdString) segmentIndex=\(segmentIndexInt) reason=watch_missing_sync_disabled")
                        updateSegmentSyncState(segment, state: "idle", progress: 0.0)
                    } else if sourceExists {
                        syncState.onWatch = false
                        logSync.warning("⚠️ RECONCILIATION: action=queued title=\"\(title)\" audiobookId=\(audiobookIdString) segmentIndex=\(segmentIndexInt) phoneSegmentSource=true originalSource=\(self.audiobookHasLocalSource(audiobook))")
                        updateSegmentSyncState(segment, state: "queued", progress: 0.0)
                    } else if audiobookHasLocalSource(audiobook) {
                        syncState.onWatch = false
                        regenerationAudiobooks[audiobook.objectID] = audiobook
                        logSync.warning("⚠️ RECONCILIATION: action=regenerate title=\"\(title)\" audiobookId=\(audiobookIdString) segmentIndex=\(segmentIndexInt) phoneSegmentSource=false originalSource=true")
                        updateSegmentSyncState(segment, state: "queued", progress: 0.0)
                    } else {
                        syncState.onWatch = false
                        let sourceError = AudiobookSegmentationRepairService.RepairError.sourceFileMissing
                        logSync.error("❌ RECONCILIATION: action=error title=\"\(title)\" audiobookId=\(audiobookIdString) segmentIndex=\(segmentIndexInt) phoneSegmentSource=false originalSource=false")
                        updateSegmentSyncState(
                            segment,
                            state: "error",
                            error: sourceError.localizedDescription,
                            progress: 0.0,
                            errorCode: Int32(sourceError.errorCode)
                        )
                    }
                    correctionCount += 1
                } else if !watchHasFile && currentState == "awaitingConfirmation" {
                    syncState.onWatch = false
                    if shouldStillSync {
                        logSync.warning("⚠️ RECONCILIATION: action=queued title=\"\(title)\" audiobookId=\(audiobookIdString) segmentIndex=\(segmentIndexInt) reason=awaiting_confirmation_missing_on_watch")
                        updateSegmentSyncState(segment, state: "queued", progress: 0.0)
                    } else {
                        logSync.info("📊 RECONCILIATION: action=idle title=\"\(title)\" audiobookId=\(audiobookIdString) segmentIndex=\(segmentIndexInt) reason=awaiting_confirmation_sync_disabled")
                        updateSegmentSyncState(segment, state: "idle", progress: 0.0)
                    }
                    correctionCount += 1
                }
            }

            if performSegmentRegeneration {
                for audiobook in regenerationAudiobooks.values {
                    await enqueueSegmentTransfer(
                        for: audiobook,
                        forceRepairIfLegacySingleSegment: false,
                        forceRepairExistingSegments: true
                    )
                }
            }

            logSync.info("📊 RECONCILIATION: Applied \(correctionCount) state corrections based on Watch inventory")

        } catch {
            logSync.error("❌ RECONCILIATION: Failed to verify segment states: \(error.localizedDescription)")
        }

        // Reconcile episode sync states against watch inventory
        let episodeFileArray = reply["episodeFiles"] as? [[String: Any]] ?? []
        var watchEpisodeIds = Set<String>()
        for fileInfo in episodeFileArray {
            if let episodeId = fileInfo["episodeId"] as? String {
                watchEpisodeIds.insert(episodeId)
            }
        }

        logSync.info("📊 RECONCILIATION: Watch reports \(episodeFileArray.count) episode files")

        // ── Promote: Watch holds the file, but the phone never recorded it ──
        //
        // The confirmation message (`episodeReceivedConfirmation`) is the only thing
        // that moves an episode to "completed". If it is lost — dropped sendMessage,
        // undelivered transferUserInfo, app killed mid-transfer — the episode stays in
        // awaitingConfirmation/transferring forever and the playlist row under-counts
        // ("3 of 5" when all 5 are really on the Watch).
        //
        // The Watch's inventory is authoritative about what it holds, so treat it as a
        // confirmation of last resort. This runs before the demotion pass below, which
        // only inspects already-completed states and therefore can never rescue these.
        if !watchEpisodeIds.isEmpty {
            let unconfirmedRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
            unconfirmedRequest.predicate = NSPredicate(
                format: "state != %@ OR onWatch == NO",
                "completed"
            )

            do {
                var promotionCount = 0
                for syncState in try context.fetch(unconfirmedRequest) {
                    guard let episode = syncState.episode,
                          let episodeId = episode.id,
                          watchEpisodeIds.contains(episodeId.uuidString) else { continue }

                    // Never resurrect an episode the user explicitly removed from the
                    // Watch — the delete command may still be in flight.
                    let currentState = (syncState.state ?? "idle").lowercased()
                    guard currentState != "removed" else { continue }

                    syncState.retryCount = 0
                    syncState.nextAutoRetryAt = nil
                    syncState.state = "completed"
                    syncState.onWatch = true
                    syncState.progress = 1.0
                    syncState.lastError = nil
                    syncState.lastErrorCode = 0
                    syncState.updatedAt = Date()
                    promotionCount += 1

                    logSync.info("📊 RECONCILIATION: action=completed episodeId=\(episodeId.uuidString) title=\"\(episode.title ?? "Episode")\" reason=watch_reports_file from=\(currentState)")
                }

                if promotionCount > 0 {
                    do { try context.save() } catch {
                        logSync.error("📊 ❌ RECONCILIATION: promotion save failed, \(promotionCount) corrections lost: \(error.localizedDescription)")
                    }
                    logSync.info("📊 RECONCILIATION: Promoted \(promotionCount) episode(s) to completed from Watch inventory")
                }
            } catch {
                logSync.error("❌ RECONCILIATION: Failed to promote confirmed episodes: \(error.localizedDescription)")
            }
        }

        let episodeRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        episodeRequest.predicate = NSPredicate(format: "state == %@ AND onWatch == YES", "completed")

        do {
            let completedEpisodeStates = try context.fetch(episodeRequest)
            let smartEpisodeIDs = Set(((try? Self.syncedSmartPlaylistEpisodes(in: context)) ?? []).map(\.objectID))
            var episodeCorrectionCount = 0

            for syncState in completedEpisodeStates {
                guard let episode = syncState.episode,
                      let episodeId = episode.id else { continue }

                let episodeIdString = episodeId.uuidString
                let watchHasFile = watchEpisodeIds.contains(episodeIdString)

                if !watchHasFile {
                    let phoneHasSource = resolveEpisodeFileURL(for: episode) != nil
                    let stillEligible = Self.isEpisodeEligibleForWatchSync(episode, in: context, smartEpisodeIDs: smartEpisodeIDs)
                    let shouldStillSync = syncState.shouldSync && stillEligible
                    let title = episode.title ?? "Episode"

                    if shouldStillSync && phoneHasSource {
                        logSync.warning("⚠️ RECONCILIATION: action=queued episodeId=\(episodeIdString) title=\"\(title)\" phoneSource=true reason=watch_missing")
                        syncState.state = "queued"
                        syncState.onWatch = false
                        syncState.progress = 0.0
                        syncState.lastError = nil
                        syncState.lastErrorCode = 0
                        syncState.updatedAt = Date()
                    } else if shouldStillSync {
                        logSync.error("❌ RECONCILIATION: action=error episodeId=\(episodeIdString) title=\"\(title)\" phoneSource=false reason=watch_and_phone_missing")
                        syncState.state = "error"
                        syncState.onWatch = false
                        syncState.progress = 0.0
                        syncState.lastError = "Episode file is missing on both iPhone and Watch. Download it again to sync."
                        syncState.lastErrorCode = 0
                        syncState.updatedAt = Date()
                    } else {
                        logSync.info("📊 RECONCILIATION: action=idle episodeId=\(episodeIdString) title=\"\(title)\" phoneSource=\(phoneHasSource) reason=watch_missing_not_desired")
                        syncState.state = "idle"
                        syncState.onWatch = false
                        syncState.progress = 0.0
                        syncState.lastError = nil
                        syncState.lastErrorCode = 0
                        syncState.shouldSync = false
                        syncState.updatedAt = Date()
                    }
                    episodeCorrectionCount += 1
                }
            }

            if episodeCorrectionCount > 0 {
                do { try context.save() } catch {
                    logSync.error("📊 ❌ RECONCILIATION: save failed, \(episodeCorrectionCount) corrections lost: \(error.localizedDescription)")
                }
                requestTransferPump(reason: "episode inventory reconciliation reset \(episodeCorrectionCount) stale states")
            }

            logSync.info("📊 RECONCILIATION: Applied \(episodeCorrectionCount) episode state corrections based on Watch inventory")

        } catch {
            logSync.error("❌ RECONCILIATION: Failed to verify episode states: \(error.localizedDescription)")
        }
    }

    #if DEBUG
    func processWatchInventoryReplyForTesting(
        reply: [String: Any],
        context: NSManagedObjectContext,
        performSegmentRegeneration: Bool = false
    ) async {
        await processWatchInventoryReply(
            reply: reply,
            context: context,
            performSegmentRegeneration: performSegmentRegeneration
        )
    }
    #endif

    /// Ensure any audiobook with shouldSync enabled is properly queued (and segments prepared)
    private func ensurePreferredSyncsAreQueued() async {
        // Recover any retryable errors whose in-memory backoff timer was lost to an app
        // kill/background suspension. Must run before the `state != 'error'` filter below
        // so re-queued items are visible to the normal queue logic.
        sweepExpiredRetryStates()

        guard canEnqueueTransfer(lane: .segment) else {
            logSync.warning("📱 💾 SEGMENT SYNC: Deferring ensurePreferredSyncs due to watch free-space backpressure")
            return
        }
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<WatchSyncState>(entityName: "WatchSyncState")
        request.predicate = NSPredicate(format: "shouldSync == YES AND state != 'error'")

        do {
            let states = try context.fetch(request)
            for syncState in states {
                guard let audiobook = syncState.audiobook else { continue }

                do {
                    let segmentObjectIDs = try await ensureSegmentsPreparedForSync(audiobook: audiobook)
                    guard !segmentObjectIDs.isEmpty else { continue }

                    // Fetch segments by audiobook rather than resolving objectIDs.
                    // The objectIDs were created on a background context and may not yet
                    // be registered in the viewContext. A database fetch is always consistent.
                    let segRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
                    segRequest.predicate = NSPredicate(format: "audiobook == %@", audiobook)
                    segRequest.sortDescriptors = [NSSortDescriptor(key: "segmentIndex", ascending: true)]
                    let segments = try context.fetch(segRequest)
                    guard !segments.isEmpty else { continue }

                    let currentSegIdx = currentSegmentIndex(for: audiobook, segments: segments)
                    var updatedAny = false
                    for segment in segments {
                        if let s = segment.value(forKey: "watchSyncState") as? NSManagedObject {
                            let currentState = ((s.value(forKey: "state") as? String) ?? "idle").lowercased()
                            let activeStates = ["queued", "transferring", "awaitingconfirmation", "preparingsegments"]

                            if !(s.value(forKey: "shouldSync") as? Bool ?? false) {
                                s.setValue(true, forKey: "shouldSync")
                                updatedAny = true
                            }

                            // Always refresh priority so the queue reflects current playback position.
                            let newPriority = segmentPriority(for: segment, currentSegIdx: currentSegIdx)
                            s.setValue(newPriority, forKey: "priority")

                            if !activeStates.contains(currentState),
                               currentState != "completed" {
                                s.setValue("queued", forKey: "state")
                                s.setValue(0.0, forKey: "progress")
                                s.setValue(Date(), forKey: "updatedAt")
                                updatedAny = true
                            }
                        }
                    }

                    if updatedAny {
                        try context.save()
                        if let id = audiobook.id {
                            await sendSegmentManifest(audiobookId: id, segments: segments)
                        }
                        requestTransferPump(reason: "ensurePreferredSyncs")
                    }
                } catch let prepError as SegmentationPreparationError {
                    switch prepError {
                    case .alreadyInProgress:
                        // Audiobook is already in preparingSegments — no state transition needed.
                        // Calling updateSyncState(.preparingSegments) would be an invalid
                        // self-transition rejected by the state machine.
                        logSync.info("📦 Segment preparation already in progress for \(audiobook.title ?? "Unknown") — state unchanged")
                    }
                } catch let repairError as AudiobookSegmentationRepairService.RepairError {
                    updateSyncState(.error, for: audiobook, error: "Failed to prepare segments for Watch sync: \(repairError.localizedDescription)", errorCode: repairError.errorCode)
                } catch {
                    updateSyncState(.error, for: audiobook, error: "Failed to prepare segments for Watch sync: \(error.localizedDescription)")
                }
            }
        } catch {
            logSync.error("Failed to ensure preferred sync queue: \(error.localizedDescription)")
        }
    }

    /// Enqueue specific missing segments reported by the Watch
    func enqueueMissingSegments(for audiobookId: UUID, segmentIndices: [Int]) {
        guard canEnqueueTransfer(lane: .segment) else {
            logSync.warning("📱 💾 SEGMENT SYNC: Deferring enqueueMissingSegments due to watch free-space backpressure")
            return
        }
        let context = PersistenceController.shared.viewContext
        let bookReq = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        bookReq.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
        bookReq.fetchLimit = 1
        
        do {
            guard let audiobook = try context.fetch(bookReq).first else { return }

            let segReq = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
            segReq.predicate = NSPredicate(format: "audiobook == %@ AND segmentIndex IN %@", audiobook, segmentIndices)
            let segments = try context.fetch(segReq)

            // Fetch all segments for this audiobook to correctly compute currentSegIdx.
            let allSegReq = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
            allSegReq.predicate = NSPredicate(format: "audiobook == %@", audiobook)
            let allSegments = try context.fetch(allSegReq)
            let currentSegIdx = currentSegmentIndex(for: audiobook, segments: allSegments)

            var updated = false
            for segment in segments {
                if let s = segment.value(forKey: "watchSyncState") as? NSManagedObject {
                    let currentState = (s.value(forKey: "state") as? String) ?? "idle"
                    let activeStates = ["queued", "transferring", "awaitingConfirmation"]
                    if !activeStates.contains(currentState.lowercased()) {
                        s.setValue(true, forKey: "shouldSync")
                        s.setValue("queued", forKey: "state")
                        s.setValue(0.0, forKey: "progress")
                        s.setValue(Date(), forKey: "updatedAt")
                        s.setValue(segmentPriority(for: segment, currentSegIdx: currentSegIdx), forKey: "priority")
                        updated = true
                    }
                }
            }
            if updated {
                do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
                requestTransferPump(reason: "enqueueMissingSegments")
            }
        } catch {
            logSync.error("Failed to enqueue missing segments: \(error.localizedDescription)")
        }
    }
}

// MARK: - Delegate Methods (called by WatchConnectivityManager)

extension WatchSyncCoordinator {

    private var supportedEpisodeExtensions: Set<String> {
        ["mp3", "m4a", "m4b", "aac", "wav"]
    }

    /// Returns true when an episode is known to use a watchOS-playable audio format.
    func isEpisodeFormatSupportedForWatch(_ episode: Episode, resolvedFileURL: URL) -> Bool {
        if let enclosureType = episode.enclosureType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !enclosureType.isEmpty {
            // Explicitly block known unsupported formats.
            if enclosureType.contains("ogg") || enclosureType.contains("opus") || enclosureType.contains("flac") {
                return false
            }

            // Allow common natively supported podcast formats.
            if enclosureType.contains("mpeg") ||
                enclosureType.contains("mp3") ||
                enclosureType.contains("mp4") ||
                enclosureType.contains("m4a") ||
                enclosureType.contains("aac") ||
                enclosureType.contains("wav") {
                return true
            }
        }

        let ext = resolvedFileURL.pathExtension.lowercased()
        return supportedEpisodeExtensions.contains(ext)
    }
    
    /// Called by WatchConnectivityManager when session activates
    func handleSessionActivation(activationState: WCSessionActivationState, error: Error?) {
        if let error = error {
            logSync.error("WatchSyncCoordinator session activation failed: \(error.localizedDescription)")
        } else {
            logSync.debug("WatchSyncCoordinator session activated: \(activationState.rawValue)")

            // Auto-retry transfers that failed due to watch session not being activated
            retryWatchSessionErrors()
            if session?.isWatchAppInstalled == true {
                handleWatchAppInstallationChanged(isInstalled: true)
            }

            // If performDeferredStartup() ran before activation completed and bailed on isPaired,
            // run it now that the session is active and paired.
            if deferredStartupSkippedDueToActivation && activationState == .activated && (session?.isPaired == true) {
                deferredStartupSkippedDueToActivation = false
                logSync.info("📱 ⏱️ SESSION: Re-running deferred startup now that session is activated and paired")
                Task { await performDeferredStartup() }
            } else {
                logSync.info("📱 ⏱️ SESSION: Reconciliation deferred - will run after iCloud migration")
                kickQueuesOnConnectivityEvent(reason: "activation")
            }
        }
    }

    func handleWatchAppInstallationChanged(isInstalled: Bool) {
        guard isInstalled else { return }
        let retriedCount = retryWatchAppInstallErrors()
        if retriedCount > 0 {
            requestTransferPump(reason: "watchAppInstalled")
        }
    }

    /// Auto-retry transfers that failed because watch session wasn't activated (error 7013)
    private func retryWatchSessionErrors() {
        logSync.info("🔄 AUTO-RETRY: Checking for failed syncs due to watch session errors")

        let context = PersistenceController.shared.viewContext

        // Check audiobook-level sync states
        let audiobookRequest = NSFetchRequest<NSManagedObject>(entityName: "WatchSyncState")
        audiobookRequest.predicate = NSPredicate(
            format: "state == %@ AND shouldSync == YES AND lastErrorCode == %d",
            "error",
            7013
        )

        var retriedCount = 0
        for syncState in (try? context.fetch(audiobookRequest)) ?? [] {
            syncState.setValue("queued", forKey: "state")
            syncState.setValue(nil, forKey: "lastError")
            syncState.setValue(0, forKey: "lastErrorCode")
            syncState.setValue(Date(), forKey: "updatedAt")
            retriedCount += 1
            logSync.info("🔄 AUTO-RETRY: Retrying audiobook sync after watch activation")
        }

        // Check segment-level sync states
        let segmentRequest = NSFetchRequest<NSManagedObject>(entityName: "SegmentSyncState")
        segmentRequest.predicate = NSPredicate(
            format: "state == %@ AND shouldSync == YES AND lastErrorCode == %d",
            "error",
            7013
        )

        for syncState in (try? context.fetch(segmentRequest)) ?? [] {
            syncState.setValue("queued", forKey: "state")
            syncState.setValue(nil, forKey: "lastError")
            syncState.setValue(0, forKey: "lastErrorCode")
            syncState.setValue(Date(), forKey: "updatedAt")
            retriedCount += 1
            logSync.info("🔄 AUTO-RETRY: Retrying segment sync after watch activation")
        }

        if retriedCount > 0 {
            do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
            logSync.info("🔄 AUTO-RETRY: Successfully queued \(retriedCount) failed sync(s) for retry")
        } else {
            logSync.debug("🔄 AUTO-RETRY: No failed syncs found to retry")
        }
    }

    @discardableResult
    func retryWatchAppInstallErrors(context overrideContext: NSManagedObjectContext? = nil) -> Int {
        let context = overrideContext ?? PersistenceController.shared.viewContext
        var retriedCount = 0
        var affectedAudiobookObjectIDs = Set<NSManagedObjectID>()

        let audiobookRequest = NSFetchRequest<WatchSyncState>(entityName: "WatchSyncState")
        audiobookRequest.predicate = NSPredicate(format: "state == %@ AND shouldSync == YES AND lastErrorCode == %d", "error", 7006)
        for syncState in (try? context.fetch(audiobookRequest)) ?? [] {
            syncState.state = "queued"
            syncState.progress = 0.0
            syncState.lastError = nil
            syncState.lastErrorCode = 0
            syncState.updatedAt = Date()
            if let audiobook = syncState.audiobook {
                affectedAudiobookObjectIDs.insert(audiobook.objectID)
            }
            retriedCount += 1
        }

        let segmentRequest = NSFetchRequest<SegmentSyncState>(entityName: "SegmentSyncState")
        segmentRequest.predicate = NSPredicate(format: "state == %@ AND shouldSync == YES AND lastErrorCode == %d", "error", 7006)
        for syncState in (try? context.fetch(segmentRequest)) ?? [] {
            syncState.state = "queued"
            syncState.progress = 0.0
            syncState.lastError = nil
            syncState.lastErrorCode = 0
            syncState.lastTransferId = nil
            syncState.updatedAt = Date()
            if let audiobook = syncState.segment?.audiobook {
                affectedAudiobookObjectIDs.insert(audiobook.objectID)
                clearSegmentManifestFingerprint(for: audiobook.id)
            }
            retriedCount += 1
        }

        let episodeRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        episodeRequest.predicate = NSPredicate(format: "state == %@ AND shouldSync == YES AND lastErrorCode == %d", "error", 7006)
        for syncState in (try? context.fetch(episodeRequest)) ?? [] {
            syncState.state = "queued"
            syncState.progress = 0.0
            syncState.lastError = nil
            syncState.lastErrorCode = 0
            syncState.lastTransferId = nil
            syncState.updatedAt = Date()
            retriedCount += 1
        }

        guard retriedCount > 0 else { return 0 }

        do {
            try context.save()
        } catch {
            logSync.error("🔄 AUTO-RETRY: Failed to save watch app install retry changes: \(error.localizedDescription)")
            return 0
        }

        for objectID in affectedAudiobookObjectIDs {
            if let audiobook = try? context.existingObject(with: objectID) as? Audiobook {
                syncAudiobookStateFromSegments(audiobook)
            }
        }

        logSync.info("🔄 AUTO-RETRY: Requeued \(retriedCount) watch sync item(s) after watch app installation")
        return retriedCount
    }
    
    /// Called by WatchConnectivityManager when reachability changes
    /// - Parameter isReachable: Current reachability state
    /// - Parameter lastReachabilityChangeAt: Timestamp of the most recent reachability
    ///   change (from WatchConnectivityManager). Used to skip orphan scavenging during
    ///   BLE flap windows, which can cancel legitimate in-flight transfers.
    func handleReachabilityChange(isReachable: Bool, lastReachabilityChangeAt: TimeInterval = 0) {
        logSync.debug("WatchSyncCoordinator reachability changed: \(isReachable)")

        if isReachable {
            noteWatchAppContact()
            // Skip orphan scavenging if the reachability change happened very recently
            // (within 5s). During BLE flaps, outstanding transfers are still in-flight
            // and scavenging can cancel legitimate transfers that haven't had time to
            // register in the DB yet.
            let now = Date().timeIntervalSince1970
            let timeSinceLastChange = lastReachabilityChangeAt > 0 ? now - lastReachabilityChangeAt : Double.infinity
            let flapWindow: TimeInterval = 5.0

            if timeSinceLastChange < flapWindow {
                logSync.debug("🛡️ REACHABILITY: Skipping orphan scavenging — within flap window (\(String(format: "%.1f", timeSinceLastChange))s < \(String(format: "%.0f", flapWindow))s)")
            } else {
                let cancelled = cancelOrphanedOutstandingTransfers(reason: "reachabilityChange")
                if cancelled > 0 {
                    logSync.warning("🧹 REACHABILITY: Cancelled \(cancelled) orphaned outstanding transfer(s)")
                }

                // A1: Reconnecting the watch must reconcile *unqueued* sync intent, not just
                // pump already-queued rows. kickQueuesOnConnectivityEvent only re-pumps existing
                // queued rows; a shouldSync audiobook whose initial enqueue never produced a
                // queued row (e.g. segment prep threw) would otherwise stay unsynced until the
                // next app launch. The episode lane already self-heals via playback-history
                // triggers; this gives the audiobook lane parity on reconnect.
                //
                // Performance: gated behind the same 5s flap window as orphan scavenging so BLE
                // flaps don't repeatedly re-scan Core Data. Run in a detached Task so the async
                // segment-prep work (whose hashing is already off-main via ChecksumCache) never
                // blocks this reachability callback. ensurePreferredSyncsAreQueued is idempotent —
                // it skips completed/active states — so an extra run is safe and cheap.
                if !reconnectReconcileInFlight {
                    reconnectReconcileInFlight = true
                    Task { [weak self] in
                        guard let self else { return }
                        await self.ensurePreferredSyncsAreQueued()
                        await self.ensurePreferredEpisodeSyncsAreQueued()
                        self.reconnectReconcileInFlight = false
                    }
                }
            }

            // Verify against the Watch's own file inventory. This is the only path that
            // promotes episodes whose confirmation message was lost (see
            // processWatchInventoryReply), so without it a playlist row can under-count
            // until the next cold launch.
            //
            // Deliberately OUTSIDE the flap-window guard above: the startup reconcile
            // usually runs while the Watch is still unreachable and bails, so reconnect
            // is the first moment this can actually succeed — and a fast reconnect
            // (<5s) is exactly when it is skipped otherwise. This is a read-only
            // inventory query, so unlike orphan scavenging it cannot cancel in-flight
            // transfers, which is the risk the flap window exists to prevent.
            //
            // Deferred briefly: a wrist raise gives only ~1-2 s of reachability, and the
            // Watch's "what is playing?" request must win that window. Starting the
            // inventory query and file pump immediately competed with it (logs
            // 2026-10-31). Queued file transfers do not need reachability, so the pump
            // still runs; the inventory query only runs if the Watch is still reachable.
            reachableFollowUpTask?.cancel()
            reachableFollowUpTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.reachableFollowUpDelay * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.reachableFollowUpTask = nil
                if WCSession.isSupported(), WCSession.default.isReachable, !self.inventoryVerifyInFlight {
                    self.inventoryVerifyInFlight = true
                    Task { [weak self] in
                        guard let self else { return }
                        await self.verifySegmentStatesWithWatch(
                            context: PersistenceController.shared.viewContext
                        )
                        self.inventoryVerifyInFlight = false
                    }
                }
                self.kickQueuesOnConnectivityEvent(reason: "reachable")
            }
        }
    }
    
    /// Called by WatchConnectivityManager when file transfer completes.
    ///
    /// Identity is resolved via `resolveTransferIdentity` which applies metadata, same-session,
    /// and file-URL fallbacks in order. Routing is done on the resolved identity, so
    /// `WCSessionFile.metadata` being nil or incomplete does not drop the completion.
    func handleFileTransferCompletion(transfer: WCSessionFileTransfer, error: Error?) {
        // Keep parsed metadata for the cleanup path (it uses transferUUID + object-identity fallback).
        let parsed = parseTransferIdentity(from: transfer.file.metadata ?? [:])
        defer {
            cleanupTransferForDidFinish(transfer: transfer, parsedIdentity: parsed)
            requestTransferPump(reason: "didFinish")
        }

        // Resolve full identity before routing — never read transfer.file.metadata below this point.
        guard let resolved = resolveTransferIdentity(from: transfer) else {
            let errorInfo = error.map { "error=\($0.localizedDescription)" } ?? "error=none"
            logSync.warning("⚠️ COMPLETION-UNRESOLVED: fileURL=\(transfer.file.fileURL.lastPathComponent) \(errorInfo) — leaving to reconciliation")
            return
        }

        switch resolved.kind {
        case .episode:
            guard let episodeId = resolved.episodeId else {
                logSync.error("Episode resolution produced no episodeId (source=\(String(describing: resolved.source)))")
                return
            }
            handleEpisodeTransferCompletion(error: error, episodeId: episodeId)

        case .segment:
            guard let audiobookId = resolved.audiobookId else {
                logSync.error("Segment resolution produced no audiobookId (source=\(String(describing: resolved.source)))")
                return
            }
            handleSegmentTransferCompletion(
                error: error,
                segmentId: resolved.segmentId,
                audiobookId: audiobookId
            )

        case .audiobook:
            guard let audiobookId = resolved.audiobookId else {
                logSync.error("Audiobook resolution produced no audiobookId (source=\(String(describing: resolved.source)))")
                return
            }
            // Legacy monolithic path: keep metadata-only routing. If metadata was missing the
            // resolver would not have returned .audiobook, so audiobookId is always from metadata here.
            handleMonolithicTransferCompletion(transfer: transfer, error: error, audiobookId: audiobookId, transferUUID: resolved.transferUUID)

        case .unknown:
            logSync.warning("Transfer completion could not be routed (source=\(String(describing: resolved.source)))")
        }
    }

    /// Called when watch confirms successful file receipt
    func handleWatchFileConfirmation(audiobookId: UUID, fileSize: Int64, segmentIndex: Int? = nil, availableStorageBytes: Int64? = nil, totalStorageBytes: Int64? = nil) {
        defer { requestTransferPump(reason: "watchFileConfirmation") }
        updateWatchAvailableStorageSnapshot(availableStorageBytes, totalStorageBytes)
        logSync.info("📥 WATCH CONFIRMED: Watch confirmed receipt of audiobook \(audiobookId) (\(fileSize) bytes) seg=\(segmentIndex.map(String.init) ?? "-")")

        let context = PersistenceController.shared.viewContext
        let bookRequest = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        bookRequest.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
        bookRequest.fetchLimit = 1

        do {
            guard let audiobook = try context.fetch(bookRequest).first else {
                logSync.error("❌ CONFIRMATION ERROR: Could not find audiobook \(audiobookId) for confirmation")
                return
            }

            if let idx = segmentIndex {
                // Segment confirmation: update that segment to completed
                let segReq = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
                segReq.predicate = NSPredicate(format: "audiobook == %@ AND segmentIndex == %d", audiobook, idx)
                segReq.fetchLimit = 1
                if let seg = try context.fetch(segReq).first {
                    resetSegmentRetryState(seg)
                    updateSegmentSyncState(seg, state: "completed", progress: 1.0)
                    resetSegmentFailureCircuitBreaker(reason: "watchConfirmation")
                } else {
                    logSync.warning("CONFIRMATION: Segment index \(idx) not found for audiobook \(audiobookId)")
                }

                // Audiobook state is automatically synced from segments
                // Just trigger a sync to ensure state reflects completion
                Task { @MainActor in
                    self.syncAudiobookStateFromSegments(audiobook)
                    let allDone = await self.checkAllSegmentsComplete(audiobook: audiobook)
                    if allDone {
                        self.deletePhoneSideSegmentFiles(for: audiobook)
                        self.logSync.info("✅ SEGMENTED SYNC COMPLETE after confirmations for \(audiobook.title ?? "Unknown")")
                    }
                }
            } else {
                // Monolithic confirmation: mark audiobook completed
                if syncState(for: audiobook) != "completed" {
                    logSync.info("📝 UPDATING STATE: Marking \(audiobook.title ?? "Unknown") as completed due to watch confirmation")
                    updateSyncState(.completed, for: audiobook, progress: 1.0)
                }
                deletePhoneSideSegmentFiles(for: audiobook)
            }
        } catch {
            logSync.error("❌ CONFIRMATION ERROR: Failed to process confirmation: \(error.localizedDescription)")
        }
    }

    /// Called when watch reports file receive error
    func handleWatchFileError(
        audiobookId: UUID,
        error: String,
        failureReason: String? = nil,
        errorCode: Int? = nil,
        segmentIndex: Int? = nil,
        availableStorageBytes: Int64? = nil,
        totalStorageBytes: Int64? = nil
    ) {
        updateWatchAvailableStorageSnapshot(availableStorageBytes, totalStorageBytes)

        let syncError = SyncError.fromMessage(
            error,
            code: errorCode ?? -1,
            audiobookId: audiobookId
        )
        logSync.error("🚨 WATCH ERROR: Watch reported file receive failure for \(audiobookId): \(error) [category=\(syncError.category) code=\(syncError.errorCode) retryable=\(syncError.isRetryable)]")

        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        request.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
        request.fetchLimit = 1

        do {
            if let audiobook = try context.fetch(request).first {
                let title = audiobook.title ?? "Unknown"
                if syncError.category == .diskSpace || isWatchStorageFailure(reason: failureReason, error: error) {
                    let errorMsg = WatchFileFailureReason.insufficientStorageMessage
                    logSync.error("❌ SYNC BLOCKED: \(title) - \(errorMsg)")
                    stopAudiobookSyncForStorageFailure(audiobook, errorMessage: errorMsg)
                    return
                }

                let errorMsg = "Watch failed to receive file: \(error)"
                if let segmentIndex {
                    let segmentRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
                    segmentRequest.predicate = NSPredicate(
                        format: "audiobook == %@ AND segmentIndex == %d",
                        audiobook, segmentIndex
                    )
                    if let segment = (try? context.fetch(segmentRequest))?.first {
                        logSync.error("❌ SEGMENT SYNC FAILED: \(title) segment \(segmentIndex) - \(errorMsg)")
                        updateSegmentSyncState(segment, state: "error", error: errorMsg, errorCode: Int32(syncError.errorCode))
                    }
                }
                logSync.error("❌ SYNC FAILED: \(title) - \(errorMsg)")
                if syncError.isRetryable {
                    recordSegmentFailureForCircuitBreaker(error: error)
                }
                updateSyncState(.error, for: audiobook, error: errorMsg, errorCode: syncError.errorCode)
                requestTransferPump(reason: "watchFileError")
            } else {
                logSync.error("❌ ERROR HANDLING: Could not find audiobook \(audiobookId) for error handling")
            }
        } catch {
            logSync.error("❌ ERROR HANDLING: Failed to fetch audiobook for error: \(error.localizedDescription)")
        }
    }

    /// The Watch's local storage cleanup evicted a synced audiobook segment. This is not a
    /// transfer failure — the file made it over and was later deleted for space — so we flip
    /// straight back to `queued` for re-transfer instead of `error`/retry-with-backoff.
    func handleWatchFileEvicted(audiobookId: UUID, segmentIndex: Int?) {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        request.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
        request.fetchLimit = 1

        guard let audiobook = (try? context.fetch(request))?.first else {
            logSync.error("❌ EVICTION HANDLING: Could not find audiobook \(audiobookId)")
            return
        }

        let title = audiobook.title ?? "Unknown"

        if let segmentIndex {
            let segmentRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
            segmentRequest.predicate = NSPredicate(format: "audiobook == %@ AND segmentIndex == %d", audiobook, segmentIndex)
            if let segment = (try? context.fetch(segmentRequest))?.first {
                logSync.warning("🧹 SEGMENT EVICTED: \(title) segment \(segmentIndex) removed by watch storage cleanup — re-queuing")
                updateSegmentSyncState(segment, state: "queued", clearTransferId: true)
            }
        }

        if audiobook.shouldSyncToWatch {
            logSync.warning("🧹 SYNC EVICTED: \(title) removed by watch storage cleanup — re-queuing")
            updateSyncState(.queued, for: audiobook)
            requestTransferPump(reason: "watchFileEvicted")
        }
    }

    /// Handle segment transfer completion using pre-resolved identity.
    ///
    /// This function must NOT read `transfer.file.metadata` for identity — all identity
    /// is provided via `segmentId` and `audiobookId` from the resolver.
    private func handleSegmentTransferCompletion(error: Error?, segmentId: UUID?, audiobookId: UUID) {
        if let nsError = error as? NSError {
            if nsError.domain == "com.apple.watchconnectivity" && nsError.code == 7013 {
                let errorMsg = WatchSyncUserMessage.fileAccessDenied
                logSync.error("📱❌ SEGMENT FILE ACCESS DENIED (7013): \(errorMsg)")
                if let segmentId {
                    updateSegmentSyncStateById(segmentId, state: "error", error: errorMsg, errorCode: 7013)
                } else {
                    logSync.error("📱❌ SEGMENT 7013: segmentId unavailable, cannot update individual segment row")
                }
                clearSegmentManifestFingerprint(for: audiobookId)
                return
            }
            if nsError.domain == "com.apple.watchconnectivity" && nsError.code == 7006 {
                logSync.warning("📱⚠️ SEGMENT WATCH APP NOT INSTALLED (7006): marking sync blocked")
                if let segmentId {
                    updateSegmentSyncStateById(
                        segmentId,
                        state: "error",
                        error: WatchSyncUserMessage.watchAppNotInstalled,
                        progress: 0.0,
                        errorCode: 7006
                    )
                } else {
                    logSync.error("📱⚠️ SEGMENT 7006: segmentId unavailable, cannot mark segment row")
                }
                clearSegmentManifestFingerprint(for: audiobookId)
                return
            }
        }

        // Fetch the segment row using the resolved segmentId when available;
        // fall back to the audiobook for logging context only.
        let context = PersistenceController.shared.viewContext

        if let segmentId {
            let segmentRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
            segmentRequest.predicate = NSPredicate(format: "id == %@", segmentId as CVarArg)
            segmentRequest.fetchLimit = 1

            do {
                guard let segment = try context.fetch(segmentRequest).first else {
                    logSync.error("Could not find segment \(segmentId) for completed transfer")
                    return
                }

                cleanupSecurityScopedResource(for: audiobookId)

                if let error = error {
                    let segmentIndex = segment.value(forKey: "segmentIndex") as? Int32 ?? 0
                    let nsError = error as NSError
                    let syncError = SyncError.from(nsError: nsError, audiobookId: audiobookId)
                    logSync.error("Segment \(segmentIndex) transfer failed: \(error.localizedDescription) [category=\(syncError.category) retryable=\(syncError.isRetryable)]")

                    if syncError.isRetryable {
                        recordSegmentFailureForCircuitBreaker(error: error.localizedDescription)
                    }

                    // Retryable failures get automatic backoff-and-retry instead of a terminal
                    // error; only fall through to terminal error once retries are exhausted or
                    // the failure category isn't retryable (matches C3's recommended fix).
                    let retryScheduled = syncError.isRetryable && scheduleSegmentRetry(
                        segmentId: segmentId,
                        audiobookId: audiobookId,
                        errorMessage: syncError.userMessage,
                        errorCode: syncError.errorCode
                    )
                    if !retryScheduled {
                        // Terminal error (retries exhausted or non-retryable). Clear the retry
                        // bookkeeping so sweepExpiredRetryStates does not re-queue this item
                        // forever: after exhaustion the last scheduleSegmentRetry left a now-past
                        // nextAutoRetryAt, which the sweep's `nextAutoRetryAt <= now` predicate
                        // would otherwise match on every pump cycle, defeating the retry cap. (R1)
                        clearSegmentRetryBookkeeping(segment)
                        updateSegmentSyncState(segment, state: "error", error: syncError.userMessage, errorCode: Int32(syncError.errorCode))
                    }
                } else {
                    let segmentIndex = segment.value(forKey: "segmentIndex") as? Int32 ?? 0
                    logSync.info("Segment \(segmentIndex) transfer sent; awaiting watch confirmation")
                    resetSegmentRetryState(segment)
                    updateSegmentSyncState(segment, state: "awaitingConfirmation", progress: 1.0)
                }
            } catch {
                logSync.error("Failed to fetch segment for transfer completion: \(error.localizedDescription)")
            }
        } else {
            // segmentId was not resolved — operate at the audiobook level as a best effort.
            logSync.warning("⚠️ SEGMENT COMPLETION: segmentId not resolved, operating at audiobook level for audiobookId=\(audiobookId)")
            if let error = error {
                logSync.error("Segment transfer (audiobook \(audiobookId)) failed: \(error.localizedDescription)")
            } else {
                logSync.info("Segment transfer (audiobook \(audiobookId)) sent; Watch confirmation will identify exact segment")
            }
        }
    }
    
    private func handleMonolithicTransferCompletion(transfer: WCSessionFileTransfer, error: Error?, audiobookId: UUID, transferUUID: String?) {
        logSync.warning("⚠️ MONOLITHIC TRANSFER PATH: Entered deprecated monolithic completion handler for audiobookId=\(audiobookId) — this path should not be exercised in production. If this fires repeatedly, investigate segment-based fallback.")
        _ = "Unknown" // We'll get the actual title from the database below
        let actualTransferUUID = transferUUID ?? "unknown"

        logSync.info("📥 TRANSFER COMPLETION: Received completion callback for audiobookId=\(audiobookId) transferUUID=\(actualTransferUUID)")

        // Check for specific WatchConnectivity errors
        if let error = error as? NSError {
            logSync.error("🚨 TRANSFER COMPLETION ERROR: domain=\(error.domain) code=\(error.code) description=\(error.localizedDescription)")

            if error.domain == "com.apple.watchconnectivity" && error.code == 7013 {
                let errorMsg = WatchSyncUserMessage.fileAccessDenied
                logSync.error("📱❌ FILE ACCESS DENIED (7013): \(errorMsg)")

                // Fetch audiobook to update sync state
                let context = PersistenceController.shared.viewContext
                let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
                request.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
                request.fetchLimit = 1

                if let audiobook = try? context.fetch(request).first {
                    logSync.error("📱❌ TRANSFER FAILED: \(audiobook.title ?? "Unknown") - \(errorMsg)")
                    updateSyncState(.error, for: audiobook, error: errorMsg, errorCode: 7013)
                }

                clearSegmentManifestFingerprint(for: audiobookId)
                return
            }
        } else {
            logSync.info("✅ TRANSFER COMPLETION SUCCESS: No error reported for transfer")
        }

        // Validate transfer UUID for diagnostics only (do not block completion on relaunch/legacy paths).
        let meta = transfer.file.metadata ?? [:]
        let incomingId = meta["transferUUID"] as? String
        let uuidMatchedActive = incomingId != nil && activeTransfers.keys.contains(incomingId!)
        let hasMonolithicSecurityScope = (activeSecurityScopedURLs[audiobookId] != nil)

        logSync.info("🔍 TRANSFER VALIDATION:")
        logSync.info("   📊 Active transfer IDs: \(self.activeTransfers.keys.joined(separator: ", "))")
        logSync.info("   📊 Received transferUUID: \(incomingId ?? "nil")")
        logSync.info("   📊 UUID match (local active map): \(uuidMatchedActive)")
        logSync.info("   📊 Monolithic security scope active: \(hasMonolithicSecurityScope)")
        logSync.info("   📊 Active security scopes: \(self.activeSecurityScopedURLs.keys.map { $0.uuidString })")
        if incomingId != nil && !uuidMatchedActive {
            logSync.warning("⚠️ TRANSFER VALIDATION: UUID not in local active map (likely relaunch/outstanding handoff)")
        }

        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        request.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
        request.fetchLimit = 1

        do {
            guard let audiobook = try context.fetch(request).first else {
                logSync.error("Could not find audiobook for completed transfer: \(audiobookId)")
                return
            }

            // Clean up security scoped resource
            cleanupSecurityScopedResource(for: audiobookId)

            let audiobookTitle = audiobook.title ?? "Unknown"

            if let error = error {
                logSync.error("❌ TRANSFER FAILED: \(audiobookTitle) - \(error.localizedDescription)")
                logSync.error("❌ TRANSFER DETAILS: audiobookId=\(audiobookId) transferUUID=\(transferUUID ?? "unknown")")
                updateSyncState(.error, for: audiobook, error: error.localizedDescription)
            } else {
                logSync.info("✅ TRANSFER SENT: \(audiobookTitle) - Awaiting watch confirmation before completion")
                logSync.info("✅ TRANSFER SUMMARY: audiobookId=\(audiobookId) transferUUID=\(transferUUID ?? "unknown") fileSize=\(transfer.file.metadata?["fileSize"] as? Int64 ?? 0)")
                // Do NOT mark completed here; finalization occurs on watch confirmation.

                // Update state to awaitingConfirmation. The watchdog handles timeouts.
                self.updateSyncState(.awaitingConfirmation, for: audiobook, progress: 1.0)

                // Optional: notify Watch we consider the send complete
                sendTransferCompletedMessage(audiobookId: audiobookId)
            }

        } catch {
            logSync.error("Failed to fetch audiobook for transfer completion: \(error.localizedDescription)")
        }
    }
    
    // MARK: - Security-Scoped Resource Management
    
    /// Establish security-scoped access to an audiobook file (async version)
    /// Returns the effective URL to use and whether security access was granted
    private func establishSecurityAccess(for audiobook: Audiobook) async -> (url: URL?, hasAccess: Bool) {
        let title = audiobook.title ?? "Unknown"

        guard let bookmarkData = audiobook.securityBookmark else {
            logSync.error("🚫 SECURITY ACCESS FAILED: \(title) - No security bookmark available")
            return (nil, false)
        }

        logSync.info("🔐 ESTABLISHING SECURITY ACCESS: \(title)")
        do {
            var isStale = false
            let resolvedURL = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )

            let hasAccess = resolvedURL.startAccessingSecurityScopedResource()
            logSync.info("🔐 BOOKMARK RESOLVED: path=\(resolvedURL.path) stale=\(isStale) access=\(hasAccess)")
            if isStale {
                logSync.warning("⚠️ SECURITY BOOKMARK STALE: \(title) - May need re-import")
            }
            return (resolvedURL, hasAccess)
        } catch {
            logSync.error("🚫 BOOKMARK RESOLUTION ERROR: \(error.localizedDescription)")
            return (nil, false)
        }
    }
    
    /// Release security-scoped resource access
    private func releaseSecurityAccess(url: URL, hasAccess: Bool) {
        if hasAccess {
            url.stopAccessingSecurityScopedResource()
            logSync.debug("🔒 Released security-scoped resource access")
        }
    }
    
    /// Clean up tracked security scoped resource for audiobook
    func cleanupSecurityScopedResource(for audiobookId: UUID) {
        if let resource = activeSecurityScopedURLs.removeValue(forKey: audiobookId) {
            releaseSecurityAccess(url: resource.url, hasAccess: resource.hasAccess)
            logSync.info("🔒 Cleaned up security scoped resource for audiobook: \(audiobookId)")
        }
    }

}
