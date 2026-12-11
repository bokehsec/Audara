//
//  PodcastDownloadManager.swift
//  Audara
//
//  Created on 2025-12-30.
//  TASK-501: Podcast Download Manager
//
//  Manages podcast episode downloads using background URLSession
//

import Foundation
@preconcurrency import CoreData
import Combine
import os

private let logDownload = Logger(subsystem: "com.audara.app", category: "downloads")
private let storageCapBlockedErrorMessage = "Podcast storage cap reached"

// MARK: - Download Progress

/// Progress information for an active download
struct DownloadProgress: Equatable {
    let episodeId: UUID
    let progress: Double  // 0.0 to 1.0
    let bytesDownloaded: Int64
    let bytesTotal: Int64

    var statusText: String {
        let percent = Int(progress * 100)
        return "Downloading... \(percent)%"
    }
}

// MARK: - Download Error

enum DownloadError: LocalizedError {
    case noEnclosureURL
    case invalidURL
    case alreadyDownloading
    case alreadyDownloaded
    case insufficientSpace(required: Int64, available: Int64)
    case networkError(Error)
    case fileSystemError(Error)
    case episodeNotFound
    case podcastNotFound
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .noEnclosureURL:
            return "Episode has no download URL"
        case .invalidURL:
            return "Episode download URL is invalid"
        case .alreadyDownloading:
            return "Episode is already downloading"
        case .alreadyDownloaded:
            return "Episode is already downloaded"
        case .insufficientSpace(let required, let available):
            let requiredMB = required / 1_000_000
            let availableMB = available / 1_000_000
            return "Not enough storage. Need \(requiredMB)MB, have \(availableMB)MB"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .fileSystemError(let error):
            return "File system error: \(error.localizedDescription)"
        case .episodeNotFound:
            return "Episode not found"
        case .podcastNotFound:
            return "Podcast not found"
        case .invalidResponse(let reason):
            return "Server did not return audio (\(reason))"
        }
    }
}

// MARK: - Auto-Download Trigger

enum AutoDownloadTrigger {
    case manual
    case startup
    case subscribe
    case background
}

private enum DownloadQueuePriority {
    case manual
    case readiness
    case autoNew
}

// MARK: - Podcast Download Manager

@MainActor
class PodcastDownloadManager: NSObject, ObservableObject {

    // MARK: - Singleton

    static let shared = PodcastDownloadManager()

    // MARK: - Published State

    @Published var activeDownloads: [UUID: DownloadProgress] = [:] {
        didSet {
            EpisodeDownloadProgressStore.shared.apply(old: oldValue, new: activeDownloads)
        }
    }
    @Published var queuedDownloads: [UUID] = []

    // MARK: - Private Properties

    private var backgroundSession: URLSession!
    private let sessionIdentifier = "com.audara.podcast.downloads"
    private let maxConcurrentDownloads = 3
    private let context: NSManagedObjectContext
    private let storageService = StorageService.shared
    private var taskEpisodeMap: [Int: UUID] = [:]  // taskIdentifier -> episodeId
    /// Last 5% bucket published to `activeDownloads` per episode.
    private var persistedProgressBuckets: [UUID: Int] = [:]
    /// Last 25% step written to Core Data per episode (missing = 0%).
    private var persistedProgressQuarters: [UUID: Int] = [:]
    /// Last 5% bucket seen per URLSession task, checked off the main actor so
    /// `didWriteData` callbacks that don't cross a bucket never hop to it.
    private nonisolated let lastReportedBucketByTask = OSAllocatedUnfairLock<[Int: Int]>(initialState: [:])
    private var periodicReadinessCancellable: AnyCancellable?
    /// False until `resumePendingDownloads` has matched saved "downloading" rows to the
    /// background session's live tasks. Before that (e.g. iOS relaunched the app in the
    /// background to deliver download events), a "downloading" row may still have a live
    /// task, so starting it again would download the same episode twice.
    private var hasResumedPendingDownloads = false
    private var loadedPlayableCancellables = Set<AnyCancellable>()

    private var autoDownloadKeepLatestCount: Int {
        let value = UserDefaults.standard.integer(forKey: "autoDownloadKeepLatestCount")
        return value > 0 ? value : 3
    }

    var prefetchNetworkAllowed: Bool {
        NetworkMonitor.shared.isOnWiFi || UserDefaults.standard.bool(forKey: "downloadOnCellular")
    }

    private var lastPrefetchAt: Date?
    private let prefetchStalenessInterval: TimeInterval = 15 * 60
    private let automaticRetryCooldown: TimeInterval = 6 * 60 * 60
    private var wifiRetryCancellable: AnyCancellable?

    // MARK: - Background Completion Handler

    var backgroundCompletionHandler: (() -> Void)?

    // MARK: - Initialization

    private override init() {
        self.context = PersistenceController.shared.container.viewContext
        super.init()
        setupBackgroundSession()
        setupWiFiRetryObserver()
        setupPeriodicReadinessReconciliation()
        // After init returns, so the two singletons never initialise each other.
        Task { @MainActor [weak self] in
            self?.observeLoadedPlayable()
        }
        #if DEBUG
        print("📥 PodcastDownloadManager initialized (deferred resume)")
        #endif
    }

    // MARK: - Deferred Startup

    /// Perform deferred startup tasks (called by DeferredStartupCoordinator)
    /// This method is called after the app UI is fully interactive, not during init
    /// Resumes pending downloads that were interrupted
    func performDeferredStartup() async {
        #if DEBUG
        print("📥 Starting deferred download resume")
        #endif

        // Snapshot live URLSession tasks first so we can validate resumed downloads.
        // getAllTasks is nonisolated/async and must be called off MainActor.
        let liveTasks: [URLSessionTask] = await withCheckedContinuation { continuation in
            backgroundSession.getAllTasks { continuation.resume(returning: $0) }
        }
        let liveTaskIds = Set(liveTasks.map { $0.taskIdentifier })

        await MainActor.run {
            self.clearTerminalTaskIdentifiers()
            self.repairStaleLocalFileURLs()
            self.resumePendingDownloads(liveTaskIds: liveTaskIds)
            // Played files kept last session because they were in the player.
            self.deleteDeferredPlayedFilesIfUnloaded()
        }

        #if DEBUG
        print("📥 Deferred download resume complete")
        #endif
    }

    /// Clear persisted task identifiers for terminal downloads.
    /// URLSession task IDs are reused across launches, so terminal rows should
    /// not retain IDs that can collide with active tasks in later sessions.
    @MainActor
    private func clearTerminalTaskIdentifiers() {
        let request = NSFetchRequest<Download>(entityName: "Download")
        request.predicate = NSPredicate(
            format: "taskIdentifier != 0 AND status IN %@",
            ["completed", "failed", "cancelled"]
        )
        guard let downloads = try? context.fetch(request), !downloads.isEmpty else { return }

        for download in downloads {
            download.taskIdentifier = 0
        }

        do {
            try context.save()
            #if DEBUG
            print("📥 Cleared stale task identifiers on \(downloads.count) terminal download(s)")
            #endif
        } catch {
            #if DEBUG
            print("⚠️ Failed to clear terminal task identifiers: \(error.localizedDescription)")
            #endif
        }
    }

    /// Clear localFileURL on episodes whose stored path no longer exists on disk.
    /// This repairs stale references left by eviction, migration, or filename scheme changes.
    @MainActor
    private func repairStaleLocalFileURLs() {
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "localFileURL != nil")
        guard let episodes = try? context.fetch(request) else { return }

        var repaired = 0
        for episode in episodes {
            guard let relativePath = episode.localFileURL else { continue }
            if storageService.existingPodcastFileURL(for: relativePath) == nil {
                episode.localFileURL = nil
                _ = EpisodeWatchSyncPolicy.handleLocalFileUnavailable(
                    for: episode,
                    clearLocalFileURL: false
                )
                // Also reset the Download entity so it can be re-queued
                if let download = episode.download, download.status == "completed" {
                    download.status = "failed"
                    download.lastError = "File missing — cleared for re-download"
                    download.lastErrorDate = Date()
                }
                repaired += 1
            }
        }

        if repaired > 0 {
            do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
            #if DEBUG
            print("📥 Repaired \(repaired) stale localFileURL(s)")
            #endif
        }
    }

    // MARK: - Session Configuration

    private func setupBackgroundSession() {
        let config = URLSessionConfiguration.background(
            withIdentifier: sessionIdentifier
        )

        // Critical settings from BackgroundDownloadSpike
        config.isDiscretionary = false  // Start immediately, don't wait for optimal conditions
        config.sessionSendsLaunchEvents = true  // Wake app when download completes
        config.shouldUseExtendedBackgroundIdleMode = true  // Extra time for processing
        config.allowsCellularAccess = true  // Allow downloads over cellular (user can disable in Settings)
        config.waitsForConnectivity = true  // Auto-retry when network becomes available

        backgroundSession = URLSession(
            configuration: config,
            delegate: self,
            delegateQueue: nil  // Use background queue
        )

        #if DEBUG
        print("📥 Background URLSession configured: \(sessionIdentifier)")
        #endif
    }

    // MARK: - Wi-Fi Retry (Phase 2B)

    private func setupWiFiRetryObserver() {
        wifiRetryCancellable = NetworkMonitor.shared.$isOnWiFi
            .removeDuplicates()
            .filter { $0 }
            .debounce(for: .seconds(3), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                guard !UserDefaults.standard.bool(forKey: "downloadOnCellular") else { return }
                self.runRepeatablePrefetch(reason: "wifi-available")
            }
    }

    private func setupPeriodicReadinessReconciliation() {
        periodicReadinessCancellable = Timer.publish(
            every: 30 * 60,
            on: .main,
            in: .common
        )
        .autoconnect()
        .sink { [weak self] _ in
            self?.runRepeatablePrefetch(reason: "periodic-active")
        }
    }

    // MARK: - Repeatable Prefetch (Phase 1B)

    /// Runs Continue Listening + On Deck prefetch.  Called on foreground return
    /// and when Wi-Fi becomes available.  Protected by a staleness guard so it
    /// does not fire more than once every 15 minutes.
    func runRepeatablePrefetch(reason: String) {
        if let last = lastPrefetchAt,
           Date().timeIntervalSince(last) < prefetchStalenessInterval {
            return
        }

        reconcileProtectedReadinessDownloads(reason: reason)
    }

    func reconcileProtectedReadinessDownloads(reason: String) {
        guard UserDefaults.standard.bool(forKey: "autoCacheEpisodes") else { return }
        guard prefetchNetworkAllowed else {
            #if DEBUG
            print("📥 Readiness reconciliation skipped (no suitable network, reason=\(reason))")
            #endif
            return
        }

        let targets = protectedReadinessEpisodes(referenceDate: Date())
        guard !targets.isEmpty else {
            lastPrefetchAt = Date()
            return
        }

        var queued = 0
        for episode in targets {
            if queueAutomaticDownloadIfNeeded(
                episode,
                source: "auto-cache",
                priority: .readiness
            ) {
                queued += 1
            }
        }

        if queued > 0 {
            #if DEBUG
            print("📥 Readiness reconciliation queued \(queued) episode(s) (reason=\(reason))")
            #endif
        }
        lastPrefetchAt = Date()
    }

    // MARK: - Public API

    /// Start downloading an episode
    /// - Parameter episode: The episode to download
    /// - Throws: DownloadError if download cannot be started
    func downloadEpisode(_ episode: Episode) throws {
        // Validation
        guard let episodeId = episode.id else {
            throw DownloadError.episodeNotFound
        }

        // Check if already downloaded
        if episode.localFileURL != nil {
            throw DownloadError.alreadyDownloaded
        }

        // Check if already downloading
        if activeDownloads[episodeId] != nil {
            throw DownloadError.alreadyDownloading
        }
        if Self.mayHaveUntrackedLiveTask(
            status: episode.download?.status,
            hasResumedPendingDownloads: hasResumedPendingDownloads
        ) {
            throw DownloadError.alreadyDownloading
        }
        if queuedDownloads.contains(episodeId) || isAdSkipDeferred(episode) {
            throw DownloadError.alreadyDownloading
        }

        // Check for enclosure URL
        guard let enclosureURLString = episode.enclosureURL,
              let enclosureURL = URL(string: enclosureURLString) else {
            throw DownloadError.noEnclosureURL
        }

        // Check available storage
        if !hasEnoughSpace(for: episode) {
            let required = episode.enclosureLength
            let available = getAvailableSpace()
            throw DownloadError.insufficientSpace(required: required, available: available)
        }

        // Create or get Download entity
        let download: Download
        if let existingDownload = episode.download {
            download = existingDownload
        } else {
            download = Download(context: context)
            download.id = UUID()
            download.episode = episode
        }

        // Update download state
        download.status = "queued"
        download.queuedAt = Date()
        download.progress = 0.0
        download.bytesDownloaded = 0
        download.bytesTotal = episode.enclosureLength
        download.downloadSource = "manual"
        download.retryCount = 0
        download.nextAutoRetryAt = nil
        download.lastError = nil
        download.lastErrorDate = nil
        download.taskIdentifier = 0

        try context.save()

        if activeDownloads.count >= maxConcurrentDownloads {
            enqueueDownload(episodeId, priority: .manual)
            #if DEBUG
            print("📥 Queued download: \(episode.title ?? "Unknown") (\(episodeId))")
            #endif
            return
        }

        try startDownload(for: episode, enclosureURL: enclosureURL, download: download)
    }

    /// Cancel an episode download
    /// - Parameter episode: The episode to cancel
    func cancelDownload(for episode: Episode) {
        guard let episodeId = episode.id,
              let download = episode.download else {
            return
        }

        if queuedDownloads.contains(episodeId) {
            dequeueDownload(episodeId)
            download.status = "cancelled"
            download.taskIdentifier = 0
            download.nextAutoRetryAt = nil
            download.lastError = nil
            download.lastErrorDate = nil
            do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
            clearProgressTracking(for: episodeId)
            startNextQueuedDownload()
            return
        }

        let taskId = Int(download.taskIdentifier)

        // Cancel the URLSession task
        let downloadObjectId = download.objectID
        let episodeTitle = episode.title ?? "Unknown"

        backgroundSession.getAllTasks { [weak self] tasks in
            Task { @MainActor in
                guard let self else { return }
                for task in tasks where task.taskIdentifier == taskId {
                    task.cancel()
                }

                // Update state
                if let download = try? self.context.existingObject(with: downloadObjectId) as? Download {
                    download.status = "cancelled"
                    download.taskIdentifier = 0
                    do { try self.context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
                }

                // Remove from tracking
                self.activeDownloads.removeValue(forKey: episodeId)
                self.taskEpisodeMap.removeValue(forKey: taskId)
                self.clearProgressTracking(for: episodeId)
                self.startNextQueuedDownload()

                #if DEBUG
                print("📥 Cancelled download: \(episodeTitle)")
                #endif
            }
        }
    }

    /// Delete a downloaded episode file
    /// - Parameter episode: The episode to delete
    /// - Throws: DownloadError if deletion fails
    func deleteDownload(for episode: Episode) throws {
        if let episodeId = episode.id {
            dequeueDownload(episodeId)
            activeDownloads.removeValue(forKey: episodeId)
            clearProgressTracking(for: episodeId)
        }

        guard let localPath = episode.localFileURL else {
            return  // Not downloaded, nothing to delete
        }

        // Resolve to absolute path
        let absoluteURL = storageService.resolvePodcastStoredPath(localPath)
        let existingURL = storageService.existingPodcastFileURL(for: localPath) ?? absoluteURL

        // Delete file
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: existingURL.path) {
            do {
                try fileManager.removeItem(at: existingURL)
                #if DEBUG
                print("📥 Deleted file: \(existingURL.lastPathComponent)")
                #endif
            } catch {
                throw DownloadError.fileSystemError(error)
            }
        }

        // Clear Episode.localFileURL
        episode.localFileURL = nil
        _ = EpisodeWatchSyncPolicy.handleLocalFileUnavailable(
            for: episode,
            clearLocalFileURL: false
        )

        // Delete Download entity
        if let download = episode.download {
            context.delete(download)
        }

        try context.save()

        #if DEBUG
        print("📥 Deleted download: \(episode.title ?? "Unknown")")
        #endif
    }

    /// Delete all completed podcast downloads, optionally excluding a specific episode
    /// (e.g. the currently-playing one). Cancels any in-progress downloads first.
    /// Returns the number of episodes whose files were deleted.
    @discardableResult
    func deleteAllDownloads(excluding excludedEpisodeId: UUID? = nil) -> Int {
        // Cancel active downloads first to prevent completed callbacks re-creating files
        for episodeId in Array(activeDownloads.keys) {
            guard episodeId != excludedEpisodeId else { continue }
            let request = NSFetchRequest<Episode>(entityName: "Episode")
            request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
            request.fetchLimit = 1
            if let episode = (try? context.fetch(request))?.first {
                cancelDownload(for: episode)
            }
        }

        // Fetch all completed downloads
        let request = NSFetchRequest<Download>(entityName: "Download")
        request.predicate = NSPredicate(format: "status == %@ AND episode.localFileURL != nil", "completed")
        let downloads = (try? context.fetch(request)) ?? []

        var deletedCount = 0
        for download in downloads {
            guard let episode = download.episode else { continue }
            if let excludedId = excludedEpisodeId, episode.id == excludedId { continue }
            try? deleteDownload(for: episode)
            deletedCount += 1
        }
        #if DEBUG
        print("📥 Deleted all downloads: \(deletedCount) episode(s)")
        #endif
        return deletedCount
    }

    // MARK: - Auto-Cache

    /// Automatically download an episode after it starts streaming, so the next
    /// play uses the local file. No-op if the episode is already downloaded or
    /// downloading, or if the user has disabled auto-caching.
    func autoDownloadIfNeeded(_ episode: Episode) {
        guard UserDefaults.standard.bool(forKey: "autoCacheEpisodes") else { return }
        _ = queueAutomaticDownloadIfNeeded(
            episode,
            source: "auto-cache",
            priority: .readiness
        )
    }

    // MARK: - Prefetch Continue Listening

    /// autoCacheEpisodes governs both reactive cache-after-play and proactive prefetch
    /// (Continue Listening + On Deck). No separate preference controls prefetch alone.

    /// Pre-cache in-progress Continue Listening episodes at startup so the next
    /// play uses a local file instead of streaming. Queued before new-episode
    /// downloads so they occupy front positions in the FIFO download queue.
    func prefetchContinueListeningEpisodes() {
        reconcileProtectedReadinessDownloads(reason: "continue-listening-prefetch")
    }

    // MARK: - Prefetch On Deck

    /// Pre-cache On Deck episodes so they play from local storage instead of
    /// streaming on first tap. Uses the same OnDeckPolicy selection as the
    /// home feed.  Queued AFTER Continue Listening but BEFORE auto-new so
    /// the FIFO download queue priority is: Continue Listening → On Deck → auto-new.
    func prefetchOnDeckEpisodes() {
        reconcileProtectedReadinessDownloads(reason: "on-deck-prefetch")
    }

    // MARK: - Auto-Download New Episodes

    /// Auto-download newly discovered episodes for a single podcast.
    /// Episodes must be newly added since the given date, marked new, and unplayed.
    func autoDownloadNewEpisodes(for podcast: Podcast, since date: Date, trigger: AutoDownloadTrigger) {
        guard UserDefaults.standard.bool(forKey: "autoDownloadNewEpisodes") else { return }
        guard podcast.autoDownload else { return }
        guard prefetchNetworkAllowed else { return }

        let targets = targetEpisodes(for: podcast, since: date, keepLatest: nil)
        for episode in targets {
            _ = autoDownloadNewEpisodeIfNeeded(episode)
        }
    }

    /// Auto-download newly discovered episodes across all podcasts.
    /// Applies a global maxDownloads cap when provided.
    func autoDownloadNewEpisodes(since date: Date, trigger: AutoDownloadTrigger, maxDownloads: Int?) {
        guard UserDefaults.standard.bool(forKey: "autoDownloadNewEpisodes") else { return }
        guard prefetchNetworkAllowed else { return }
        let downloadLimit = maxDownloads ?? Int.max
        var remaining = max(0, downloadLimit)

        let request: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        request.predicate = NSPredicate(format: "autoDownload == YES")
        let podcasts = (try? context.fetch(request)) ?? []

        for podcast in podcasts {
            guard remaining > 0 else { break }
            let targets = targetEpisodes(for: podcast, since: date, keepLatest: nil)
            for episode in targets {
                guard remaining > 0 else { break }
                if autoDownloadNewEpisodeIfNeeded(episode) {
                    remaining -= 1
                }
            }
        }
    }

    /// Auto-download existing "new" episodes on startup, even if they were added earlier.
    /// Applies a global maxDownloads cap when provided.
    func autoDownloadExistingNewEpisodes(trigger: AutoDownloadTrigger, maxDownloads: Int?) {
        guard UserDefaults.standard.bool(forKey: "autoDownloadNewEpisodes") else { return }
        guard prefetchNetworkAllowed else { return }
        let downloadLimit = maxDownloads ?? Int.max
        var remaining = max(0, downloadLimit)
        let recentReleaseCutoff = NewEpisodesPolicy.cutoffDate()

        let request: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        request.predicate = NSPredicate(format: "autoDownload == YES")
        let podcasts = (try? context.fetch(request)) ?? []

        for podcast in podcasts {
            guard remaining > 0 else { break }
            let targets = targetEpisodes(for: podcast, since: nil, keepLatest: nil, recentReleaseCutoff: recentReleaseCutoff)
            for episode in targets {
                guard remaining > 0 else { break }
                if autoDownloadNewEpisodeIfNeeded(episode) {
                    remaining -= 1
                }
            }
        }
    }

    /// Remove older auto-downloaded episodes so only the most recent `keepLatest` remain.
    func trimAutoNewDownloads(for podcast: Podcast, keepLatest: Int) {
        guard keepLatest > 0 else { return }

        let request = NSFetchRequest<Download>(entityName: "Download")
        request.predicate = NSPredicate(
            format: "downloadSource == %@ AND status == %@ AND episode.podcast == %@",
            "auto-new",
            "completed",
            podcast
        )
        guard let downloads = try? context.fetch(request), !downloads.isEmpty else { return }

        let targetIds = Set(
            targetEpisodes(
                for: podcast,
                since: nil,
                keepLatest: keepLatest,
                recentReleaseCutoff: NewEpisodesPolicy.cutoffDate()
            ).compactMap { $0.id }
        )

        let protectedIDs = Set(protectedReadinessEpisodes(referenceDate: Date()).map(\.objectID))
        for download in downloads {
            guard let episode = download.episode,
                  let episodeId = episode.id else { continue }
            if targetIds.contains(episodeId) || protectedIDs.contains(episode.objectID) { continue }

            if let episode = download.episode, episode.localFileURL != nil {
                try? deleteDownload(for: episode)
                continue
            }

            if let episode = download.episode {
                episode.localFileURL = nil
                _ = EpisodeWatchSyncPolicy.handleLocalFileUnavailable(
                    for: episode,
                    clearLocalFileURL: false
                )
            }
            context.delete(download)
        }

        do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
    }

    /// Trim auto-downloaded episodes for all podcasts.
    func trimAllAutoNewDownloads(keepLatest: Int) {
        guard keepLatest > 0 else { return }
        let request: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        if let podcasts = try? context.fetch(request) {
            for podcast in podcasts {
                trimAutoNewDownloads(for: podcast, keepLatest: keepLatest)
            }
        }
    }

    private func autoDownloadNewEpisodeIfNeeded(_ episode: Episode) -> Bool {
        queueAutomaticDownloadIfNeeded(
            episode,
            source: "auto-new",
            priority: .autoNew
        )
    }

    // MARK: - Played Episode Handling

    func handleEpisodesMarkedPlayed(_ episodes: [Episode]) {
        guard !episodes.isEmpty else { return }

        var affectedPodcastIds: Set<NSManagedObjectID> = []
        let loadedEpisodeID = currentlyLoadedEpisodeID

        for episode in episodes {
            if let podcast = episode.podcast {
                affectedPodcastIds.insert(podcast.objectID)
            }

            if let episodeId = episode.id,
               (activeDownloads[episodeId] != nil || queuedDownloads.contains(episodeId)) {
                cancelDownload(for: episode)
            }

            if episode.localFileURL != nil {
                if let episodeId = episode.id, episodeId == loadedEpisodeID {
                    // Still in the player: deleting now would make the next reload
                    // stream or fail offline. Delete once it is no longer loaded.
                    deferredPlayedDeletionIDs.insert(episodeId)
                    continue
                }
                try? deleteDownload(for: episode)
                continue
            }

            // No local file; remove lingering download record if not active/queued
            if let download = episode.download,
               let episodeId = episode.id,
               activeDownloads[episodeId] == nil,
               !queuedDownloads.contains(episodeId) {
                context.delete(download)
                do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
            }
        }

        for podcastId in affectedPodcastIds {
            guard let podcast = try? context.existingObject(with: podcastId) as? Podcast else { continue }
            topUpAutoDownloadsIfNeeded(for: podcast, maxDownloads: nil)
        }
        reconcileProtectedReadinessDownloads(reason: "episodes-marked-played")
    }

    // MARK: - Deferred Deletion of the Loaded Episode

    private static let deferredPlayedDeletionDefaultsKey = "deferredPlayedFileDeletionEpisodeIDs"

    private var currentlyLoadedEpisodeID: UUID? {
        (AudioManager.shared.currentPlayable as? Episode)?.id
    }

    /// Played episodes whose file was kept because they were loaded in the player.
    /// Persisted so the deletion still happens after a relaunch.
    private var deferredPlayedDeletionIDs: Set<UUID> {
        get {
            let stored = UserDefaults.standard.stringArray(forKey: Self.deferredPlayedDeletionDefaultsKey) ?? []
            return Set(stored.compactMap(UUID.init(uuidString:)))
        }
        set {
            if newValue.isEmpty {
                UserDefaults.standard.removeObject(forKey: Self.deferredPlayedDeletionDefaultsKey)
            } else {
                UserDefaults.standard.set(newValue.map(\.uuidString).sorted(), forKey: Self.deferredPlayedDeletionDefaultsKey)
            }
        }
    }

    /// Follows the player's loaded item: mirrors it into `StorageService` so clean-up
    /// protects it, and deletes deferred played files once their episode is unloaded.
    private func observeLoadedPlayable() {
        let loadedEpisodeIDs = AudioManager.shared.$currentPlayable
            .map { ($0 as? Episode)?.id }
            .removeDuplicates()

        loadedPlayableCancellables.insert(
            loadedEpisodeIDs.sink { episodeID in
                StorageService.shared.currentlyLoadedEpisodeID = episodeID
            }
        )
        // Debounced so a brief swap (e.g. a failed load reverting to the previous
        // item) doesn't delete the file of the episode that ends up loaded again.
        loadedPlayableCancellables.insert(
            loadedEpisodeIDs
                .dropFirst()
                .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.deleteDeferredPlayedFilesIfUnloaded()
                }
        )
    }

    /// Deletes deferred played files whose episode is no longer loaded, is still
    /// played, and is not protected by storage clean-up rules.
    func deleteDeferredPlayedFilesIfUnloaded() {
        let pending = deferredPlayedDeletionIDs
        guard !pending.isEmpty else { return }

        let loadedID = currentlyLoadedEpisodeID
        let protectedIDs = storageService.protectedReadinessEpisodeIDs(
            context: context,
            loadedEpisodeID: loadedID
        )
        var remaining = pending
        for episodeId in pending where episodeId != loadedID {
            remaining.remove(episodeId)
            guard let episode = fetchEpisode(episodeId),
                  Self.shouldDeleteDeferredPlayedFile(
                    episode,
                    loadedEpisodeID: loadedID,
                    protectedEpisodeIDs: protectedIDs
                  ) else { continue }
            try? deleteDownload(for: episode)
        }
        deferredPlayedDeletionIDs = remaining
    }

    static func shouldDeleteDeferredPlayedFile(
        _ episode: Episode,
        loadedEpisodeID: UUID?,
        protectedEpisodeIDs: Set<NSManagedObjectID>
    ) -> Bool {
        guard let episodeId = episode.id, episodeId != loadedEpisodeID else { return false }
        return episode.isPlayed
            && episode.localFileURL != nil
            && !protectedEpisodeIDs.contains(episode.objectID)
    }

    func topUpAutoDownloadsIfNeeded(for podcast: Podcast, maxDownloads: Int?) {
        guard UserDefaults.standard.bool(forKey: "autoDownloadNewEpisodes") else { return }
        guard podcast.autoDownload else { return }
        guard prefetchNetworkAllowed else { return }

        let targets = targetEpisodes(
            for: podcast,
            since: nil,
            keepLatest: nil,
            recentReleaseCutoff: NewEpisodesPolicy.cutoffDate()
        )
        var remaining = maxDownloads ?? Int.max

        for episode in targets {
            guard remaining > 0 else { break }
            if autoDownloadNewEpisodeIfNeeded(episode) {
                remaining -= 1
            }
        }
    }

    // MARK: - Private Helpers

    private func orderedEpisodes(for podcast: Podcast) -> [Episode] {
        PodcastEpisodeOrdering.orderedEpisodes(for: podcast)
    }

    private func targetEpisodes(
        for podcast: Podcast,
        since date: Date?,
        keepLatest: Int?,
        recentReleaseCutoff: Date? = nil
    ) -> [Episode] {
        let keepLatest = keepLatest ?? autoDownloadKeepLatestCount
        let episodes = orderedEpisodes(for: podcast)
        let recentReleaseCutoff = recentReleaseCutoff ?? NewEpisodesPolicy.cutoffDate()

        let filtered = episodes.filter { episode in
            guard episode.isNew, !episode.isPlayed else { return false }
            guard NewEpisodesPolicy.isRecentRelease(episode, cutoffDate: recentReleaseCutoff) else { return false }
            if let date {
                guard let added = episode.dateAdded else { return false }
                return added >= date
            }
            return true
        }

        if filtered.isEmpty { return [] }
        return Array(filtered.prefix(keepLatest))
    }

    private func enqueueDownload(_ episodeId: UUID, priority: DownloadQueuePriority = .autoNew) {
        if !queuedDownloads.contains(episodeId) {
            switch priority {
            case .autoNew:
                queuedDownloads.append(episodeId)
            case .manual, .readiness:
                let insertionIndex = queuedDownloads.firstIndex { queuedEpisodeId in
                    guard let queuedEpisode = fetchEpisode(queuedEpisodeId) else { return false }
                    return queuedEpisode.download?.downloadSource == "auto-new"
                } ?? queuedDownloads.count
                queuedDownloads.insert(episodeId, at: insertionIndex)
            }
        }
    }

    private func dequeueDownload(_ episodeId: UUID) {
        if let index = queuedDownloads.firstIndex(of: episodeId) {
            queuedDownloads.remove(at: index)
        }
    }

    private func queuePriority(for downloadSource: String?) -> DownloadQueuePriority {
        switch downloadSource {
        case "manual":
            return .manual
        case "auto-cache":
            return .readiness
        default:
            return .autoNew
        }
    }

    private func protectedReadinessEpisodes(referenceDate: Date) -> [Episode] {
        var ordered: [Episode] = []
        var seen = Set<NSManagedObjectID>()

        for episode in (try? HomeFeedPolicy.visiblePodcastContinueListeningEpisodes(
            in: context,
            referenceDate: referenceDate
        )) ?? [] where seen.insert(episode.objectID).inserted {
            ordered.append(episode)
        }

        for episode in SmartPlaylistSystemKey.onDeck.resolveEpisodes(in: context, caller: .readiness)
            where seen.insert(episode.objectID).inserted {
            ordered.append(episode)
        }

        // Episodes of custom "Sync to Watch" playlists. Without this, playlist
        // episodes the user never downloaded stay stream-only and never reach the
        // Watch (a transfer needs a local file). The per-playlist cap
        // (WatchPlaylistSyncLimit) bounds how much of a large back-catalogue is
        // pulled down; the same cap governs the transfer queue and the Watch's
        // authoritative library so all three agree.
        for episode in watchSyncPlaylistReadinessEpisodes()
            where seen.insert(episode.objectID).inserted {
            ordered.append(episode)
        }

        return ordered
    }

    /// Episodes belonging to any `syncToWatch` playlist (manual or smart), capped by
    /// the user's `WatchPlaylistSyncLimit`, that should be downloaded so they are ready
    /// to transfer to the Watch.
    private func watchSyncPlaylistReadinessEpisodes() -> [Episode] {
        storageService.watchSyncPlaylistReadinessEpisodes(in: context)
    }

    private func isProtectedReadinessEpisode(_ episode: Episode, referenceDate: Date = Date()) -> Bool {
        protectedReadinessEpisodes(referenceDate: referenceDate).contains { $0.objectID == episode.objectID }
    }

    @discardableResult
    private func queueAutomaticDownloadIfNeeded(
        _ episode: Episode,
        source: String,
        priority: DownloadQueuePriority
    ) -> Bool {
        guard let episodeId = episode.id else { return false }

        if episode.playableFileURL != nil { return false }
        if activeDownloads[episodeId] != nil || queuedDownloads.contains(episodeId) || isAdSkipDeferred(episode) { return false }
        if Self.mayHaveUntrackedLiveTask(
            status: episode.download?.status,
            hasResumedPendingDownloads: hasResumedPendingDownloads
        ) { return false }

        guard let enclosureURLString = episode.enclosureURL,
              let enclosureURL = URL(string: enclosureURLString) else { return false }

        guard hasEnoughSpace(for: episode) else {
            #if DEBUG
            print("📥 \(source) skipped (insufficient disk space): \(episode.title ?? "Unknown")")
            #endif
            return false
        }

        guard storageService.canAcceptAutomaticDownload(
            requiredBytes: episode.enclosureLength,
            container: PersistenceController.shared.container,
            keepLatestCount: autoDownloadKeepLatestCount
        ) else {
            #if DEBUG
            print("📥 \(source) skipped (podcast storage cap would be exceeded): \(episode.title ?? "Unknown")")
            #endif
            return false
        }

        let now = Date()
        let download: Download
        if let existingDownload = episode.download {
            let bypassRetryCooldown = Self.isStorageCapBlockedFailure(existingDownload)
            guard Self.isAutomaticRetryAllowed(
                for: existingDownload,
                now: now,
                bypassCooldownForStorageBlock: bypassRetryCooldown
            ) else { return false }
            if existingDownload.status == "failed" {
                Self.resetAutomaticFailureState(existingDownload)
            }
            download = existingDownload
        } else {
            download = Download(context: context)
            download.id = UUID()
            download.episode = episode
        }

        download.status = "queued"
        download.queuedAt = now
        download.progress = 0.0
        download.bytesDownloaded = 0
        download.bytesTotal = episode.enclosureLength
        download.downloadSource = source
        download.retryCount = 0
        download.nextAutoRetryAt = nil
        download.lastError = nil
        download.lastErrorDate = nil
        download.taskIdentifier = 0

        do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }

        if activeDownloads.count >= maxConcurrentDownloads {
            enqueueDownload(episodeId, priority: priority)
            #if DEBUG
            print("📥 \(source) queued: \(episode.title ?? "Unknown")")
            #endif
            return true
        }

        do {
            try startDownload(for: episode, enclosureURL: enclosureURL, download: download)
            #if DEBUG
            print("📥 \(source) started: \(episode.title ?? "Unknown")")
            #endif
            return true
        } catch {
            #if DEBUG
            print("📥 \(source) failed to start: \(error.localizedDescription)")
            #endif
            return false
        }
    }

    static func isAutomaticRetryAllowed(
        for download: Download,
        now: Date,
        bypassCooldownForStorageBlock: Bool = false
    ) -> Bool {
        guard download.status == "failed" else { return true }

        if download.retryCount < 0 {
            return false
        }

        if bypassCooldownForStorageBlock && isStorageCapBlockedFailure(download) {
            return true
        }

        guard let nextAutoRetryAt = download.nextAutoRetryAt else {
            return true
        }

        return nextAutoRetryAt <= now
    }

    /// True when a saved "downloading" row has not yet been checked against the
    /// background session's live tasks, so a task for it may still be running.
    nonisolated static func mayHaveUntrackedLiveTask(
        status: String?,
        hasResumedPendingDownloads: Bool
    ) -> Bool {
        !hasResumedPendingDownloads && status == "downloading"
    }

    static func resetAutomaticFailureState(_ download: Download) {
        download.retryCount = 0
        download.nextAutoRetryAt = nil
        download.lastError = nil
        download.lastErrorDate = nil
    }

    static func isStorageCapBlockedFailure(_ download: Download) -> Bool {
        download.status == "failed" && download.lastError == storageCapBlockedErrorMessage
    }

    private func startDownload(for episode: Episode, enclosureURL: URL, download: Download) throws {
        guard let episodeId = episode.id else {
            throw DownloadError.episodeNotFound
        }

        // Upgrade insecure http:// enclosure URLs to https:// at point of use.
        // App Transport Security blocks non-HTTPS loads (error -1022), which
        // silently fails downloads for feeds that still advertise http URLs
        // (e.g. BBC's open.live.bbc.co.uk). Most such hosts also serve the same
        // asset over TLS, so this recovers the download without loosening ATS.
        // The stored enclosureURL is left untouched.
        var requestURL = Self.upgradingToHTTPSIfInsecure(enclosureURL)

        // PinePods ad skipping (PP-2): a show with "Skip Ads" on downloads the server's copy,
        // which the ad marks fit. The server URL stays as is (a LAN server is plain http) and
        // carries the API key, so it is never logged or stored.
        switch adSkipSource(episode, download) {
        case .publisher:
            adSkipDeferred.remove(episodeId)
        case .server(let serverURL):
            adSkipDeferred.remove(episodeId)
            requestURL = serverURL
        case .waiting:
            // Deferred: not active, not blocking the queue. The row stays "queued", so a
            // relaunch re-evaluates it; the coordinator calls `resumeAdSkipDeferredDownload`.
            adSkipDeferred.insert(episodeId)
            return
        }

        let task = backgroundSession.downloadTask(with: requestURL)
        // Stable task metadata: persist episode UUID instead of destination path.
        // Path-based task resolution is ambiguous when URLSession task IDs are reused.
        task.taskDescription = episodeId.uuidString
        download.taskIdentifier = Int64(task.taskIdentifier)
        download.status = "downloading"
        download.startedAt = Date()
        download.progress = 0.0
        download.bytesDownloaded = 0
        download.bytesTotal = episode.enclosureLength
        try context.save()

        taskEpisodeMap[task.taskIdentifier] = episodeId
        activeDownloads[episodeId] = DownloadProgress(
            episodeId: episodeId,
            progress: 0.0,
            bytesDownloaded: 0,
            bytesTotal: episode.enclosureLength
        )
        persistedProgressBuckets[episodeId] = Self.progressBucket(for: 0.0)

        task.resume()
        #if DEBUG
        print("📥 Started download: \(episode.title ?? "Unknown") (\(episodeId))")
        #endif
    }

    /// Returns the URL with its scheme upgraded from `http` to `https`, leaving
    /// already-secure or non-HTTP URLs unchanged. Used so ATS doesn't block
    /// downloads for feeds that advertise insecure enclosure URLs.
    nonisolated static func upgradingToHTTPSIfInsecure(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "http",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.scheme = "https"
        return components.url ?? url
    }

    // MARK: PinePods ad skipping (PP-2)

    /// Episodes deferred while PinePods prepares its copy (not active, not in `queuedDownloads`).
    private var adSkipDeferred = Set<UUID>()

    /// Where a download should come from. Replaceable in tests.
    var adSkipSource: (Episode, Download) -> PinePodsAdSkipSource = {
        PinePodsAdSkipCoordinator.shared.downloadSource(for: $0, download: $1)
    }

    /// True while the episode waits for the coordinator's decision. A cancelled, deleted or
    /// finished episode is forgotten.
    private func isAdSkipDeferred(_ episode: Episode) -> Bool {
        guard let id = episode.id, adSkipDeferred.contains(id) else { return false }
        if episode.download?.status == "queued", episode.localFileURL == nil { return true }
        adSkipDeferred.remove(id)
        return false
    }

    /// The coordinator decided: put the deferred episode back in the queue and start it.
    func resumeAdSkipDeferredDownload(_ episodeId: UUID) {
        guard adSkipDeferred.remove(episodeId) != nil,
              let episode = fetchEpisode(episodeId),
              let download = episode.download,
              download.status == "queued",
              episode.localFileURL == nil else { return }
        enqueueDownload(episodeId, priority: queuePriority(for: download.downloadSource))
        startNextQueuedDownload()
    }

    /// Starts queued downloads until `maxConcurrentDownloads` are active or the
    /// queue is empty. A queued item that is skipped or fails to start does not
    /// stop the rest from starting.
    private func startNextQueuedDownload() {
        Self.fillDownloadSlots(
            maxConcurrent: maxConcurrentDownloads,
            activeCount: { activeDownloads.count },
            dequeueNext: { queuedDownloads.isEmpty ? nil : queuedDownloads.removeFirst() },
            start: { startQueuedDownload($0) }
        )
    }

    /// Pops queued items and hands each to `start` while fewer than `maxConcurrent`
    /// downloads are active. `start` may fail or skip an item; the loop carries on.
    static func fillDownloadSlots(
        maxConcurrent: Int,
        activeCount: () -> Int,
        dequeueNext: () -> UUID?,
        start: (UUID) -> Void
    ) {
        while activeCount() < maxConcurrent, let episodeId = dequeueNext() {
            start(episodeId)
        }
    }

    private func startQueuedDownload(_ episodeId: UUID) {
        guard let episode = fetchEpisode(episodeId),
              let download = episode.download else {
            return
        }

        guard download.status == "queued" else {
            return
        }

        guard let enclosureURLString = episode.enclosureURL,
              let enclosureURL = URL(string: enclosureURLString) else {
            download.status = "failed"
            download.retryCount = -1
            download.nextAutoRetryAt = nil
            download.lastError = DownloadError.noEnclosureURL.localizedDescription
            download.lastErrorDate = Date()
            do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
            return
        }

        if download.downloadSource != "manual",
           !storageService.canAcceptAutomaticDownload(
            requiredBytes: episode.enclosureLength,
            container: PersistenceController.shared.container,
            keepLatestCount: autoDownloadKeepLatestCount
           ) {
            download.status = "failed"
            download.retryCount = 0
            download.nextAutoRetryAt = Date().addingTimeInterval(automaticRetryCooldown)
            download.lastError = storageCapBlockedErrorMessage
            download.lastErrorDate = Date()
            do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
            #if DEBUG
            print("📥 Deferred automatic download until storage is available: \(episode.title ?? "Unknown")")
            #endif
            return
        }

        do {
            try startDownload(for: episode, enclosureURL: enclosureURL, download: download)
        } catch {
            download.status = "failed"
            download.retryCount = -1
            download.nextAutoRetryAt = nil
            download.lastError = error.localizedDescription
            download.lastErrorDate = Date()
            do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
        }
    }

    /// Resume pending downloads on app launch.
    /// - Parameter liveTaskIds: Task identifiers currently active in the background URLSession.
    ///   Downloads marked "downloading" whose task is absent from this set are orphaned
    ///   (the session was torn down before they finished) and are re-queued rather than
    ///   ghost-occupying an active download slot indefinitely.
    private func resumePendingDownloads(liveTaskIds: Set<Int>) {
        defer { hasResumedPendingDownloads = true }
        let fetchRequest = NSFetchRequest<Download>(entityName: "Download")
        fetchRequest.predicate = NSPredicate(format: "status == %@ OR status == %@", "downloading", "queued")

        do {
            let pendingDownloads = try context.fetch(fetchRequest)

            if !pendingDownloads.isEmpty {
                #if DEBUG
                print("📥 Found \(pendingDownloads.count) pending downloads to resume")
                #endif
            }

            for download in pendingDownloads {
                guard let episode = download.episode,
                      let episodeId = episode.id else {
                    continue
                }

                if download.status == "queued" {
                    enqueueDownload(episodeId, priority: queuePriority(for: download.downloadSource))
                    #if DEBUG
                    print("📥 Resumed queued download: \(episode.title ?? "Unknown")")
                    #endif
                } else {
                    // Validate that the background task still exists.
                    // If the app was force-quit mid-download the URLSession task is gone;
                    // keeping the entry in activeDownloads would ghost-occupy a slot forever.
                    let taskId = Int(download.taskIdentifier)
                    if taskId > 0 && liveTaskIds.contains(taskId) {
                        activeDownloads[episodeId] = DownloadProgress(
                            episodeId: episodeId,
                            progress: download.progress,
                            bytesDownloaded: download.bytesDownloaded,
                            bytesTotal: download.bytesTotal
                        )
                        persistedProgressBuckets[episodeId] = Self.progressBucket(for: download.progress)
                        persistedProgressQuarters[episodeId] = Self.progressBucket(for: download.progress) / 5
                        taskEpisodeMap[taskId] = episodeId
                        #if DEBUG
                        print("📥 Resumed tracking: \(episode.title ?? "Unknown")")
                        #endif
                    } else {
                        // Orphaned — re-queue so it restarts cleanly
                        download.status = "queued"
                        download.taskIdentifier = 0
                        do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
                        enqueueDownload(episodeId, priority: queuePriority(for: download.downloadSource))
                        #if DEBUG
                        print("📥 Re-queued orphaned download: \(episode.title ?? "Unknown")")
                        #endif
                    }
                }
            }

            startNextQueuedDownload()
        } catch {
            #if DEBUG
            print("❌ Failed to resume pending downloads: \(error)")
            #endif
        }
    }

    /// Fetch episode by ID
    private func fetchEpisode(_ episodeId: UUID) -> Episode? {
        let fetchRequest = NSFetchRequest<Episode>(entityName: "Episode")
        fetchRequest.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
        fetchRequest.fetchLimit = 1

        do {
            return try context.fetch(fetchRequest).first
        } catch {
            #if DEBUG
            print("❌ Failed to fetch episode: \(error)")
            #endif
            return nil
        }
    }

    nonisolated private func resolveDownloadDestination(taskId: Int) -> URL? {
        let context = PersistenceController.shared.container.newBackgroundContext()
        var destinationURL: URL?
        context.performAndWait {
            let request = NSFetchRequest<Download>(entityName: "Download")
            request.predicate = NSPredicate(
                format: "taskIdentifier == %d AND status == %@",
                taskId,
                "downloading"
            )
            request.fetchLimit = 1
            request.sortDescriptors = [
                NSSortDescriptor(key: "startedAt", ascending: false),
                NSSortDescriptor(key: "queuedAt", ascending: false)
            ]

            guard let download = try? context.fetch(request).first,
                  let episode = download.episode else {
                return
            }
            destinationURL = StorageService.shared.episodeFileURL(for: episode)
        }

        return destinationURL
    }

    /// Files smaller than this are only rejected when the feed states a size of at
    /// least `minimumStatedLengthForSizeCheck`; with no stated size they are kept.
    nonisolated static let implausiblySmallDownloadBytes: Int64 = 100_000
    nonisolated static let minimumStatedLengthForSizeCheck: Int64 = 1_000_000
    nonisolated static let maximumHTMLPageBytes: Int64 = 1_000_000

    /// Why a finished download is not the episode's audio, or nil to keep it.
    /// Rejects non-2xx HTTP responses, HTML pages (error or captive-portal pages),
    /// and a tiny file when the feed says the episode is at least 1 MB. Deliberately
    /// conservative: a small file with an unknown expected size is never rejected.
    nonisolated static func downloadRejectionReason(
        response: URLResponse?,
        downloadedBytes: Int64?,
        expectedLength: Int64
    ) -> String? {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            return "HTTP \(http.statusCode)"
        }
        // HTML only counts when the file is page-sized: a host that mislabels a real
        // episode as text/html must still download.
        if let mimeType = response?.mimeType?.lowercased(), mimeType == "text/html",
           (downloadedBytes ?? 0) < maximumHTMLPageBytes {
            return "web page instead of audio (\(mimeType))"
        }
        if let downloadedBytes,
           expectedLength >= minimumStatedLengthForSizeCheck,
           downloadedBytes < implausiblySmallDownloadBytes {
            return "\(downloadedBytes) bytes received, feed states \(expectedLength)"
        }
        return nil
    }

    /// The feed's stated enclosure size for an episode (0 when unknown).
    nonisolated private func resolveExpectedLength(episodeId: UUID) -> Int64 {
        let context = PersistenceController.shared.container.newBackgroundContext()
        var length: Int64 = 0
        context.performAndWait {
            let request = NSFetchRequest<Episode>(entityName: "Episode")
            request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
            request.fetchLimit = 1
            length = (try? context.fetch(request).first)?.enclosureLength ?? 0
        }
        return length
    }

    nonisolated private func resolveDownloadDestination(episodeId: UUID) -> URL? {
        let context = PersistenceController.shared.container.newBackgroundContext()
        var destinationURL: URL?
        context.performAndWait {
            let request = NSFetchRequest<Episode>(entityName: "Episode")
            request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
            request.fetchLimit = 1

            guard let episode = try? context.fetch(request).first else {
                return
            }
            destinationURL = StorageService.shared.episodeFileURL(for: episode)
        }

        return destinationURL
    }

    @MainActor
    private func finalizeDownloadSuccess(taskId: Int, episodeId: UUID?, finalURL: URL, fromPinePodsServer: Bool = false) {
        let resolvedEpisodeId: UUID?
        let resolvedEpisode: Episode?
        if let episodeId {
            resolvedEpisodeId = episodeId
            resolvedEpisode = fetchEpisode(episodeId)
        } else {
            let fallback = resolveEpisodeForTask(taskId)
            resolvedEpisodeId = fallback.0
            resolvedEpisode = fallback.1
        }

        guard let episode = resolvedEpisode else {
            #if DEBUG
            print("❌ Episode not found for task \(taskId) after move — deleting orphaned file")
            #endif
            // Clean up the moved file to prevent orphan on disk
            try? FileManager.default.removeItem(at: finalURL)
            return
        }

        episode.localFileURL = storageService.makeRelative(finalURL)
        let episodeObjectID = episode.objectID
        let podcastObjectID = episode.podcast?.objectID

        if let download = episode.download {
            download.status = "completed"
            download.completedAt = Date()
            download.progress = 1.0
            download.retryCount = 0
            download.nextAutoRetryAt = nil
            download.taskIdentifier = 0
        }
        let downloadSource = episode.download?.downloadSource

        do {
            try context.save()
        } catch {
            #if DEBUG
            print("❌ Failed to save download completion: \(error)")
            #endif
        }

        if let episodeId = resolvedEpisodeId {
            activeDownloads.removeValue(forKey: episodeId)
            clearProgressTracking(for: episodeId)
        }
        taskEpisodeMap.removeValue(forKey: taskId)
        PinePodsAdSkipCoordinator.shared.downloadFinished(episode: episode, fromServer: fromPinePodsServer)
        startNextQueuedDownload()
        reconcileProtectedReadinessDownloads(reason: "download-complete")

        #if DEBUG
        print("📥 ✅ Download complete: \(episode.title ?? "Unknown")")
        #endif

        schedulePostCompletionWork(
            episodeObjectID: episodeObjectID,
            podcastObjectID: podcastObjectID,
            downloadSource: downloadSource,
            keepLatestCount: autoDownloadKeepLatestCount
        )
    }

    /// A finished download that could not be kept (file move failed, or the server
    /// sent an error/web page instead of audio). Recorded as a retryable failure so
    /// the normal backoff applies instead of blocking automatic retries forever.
    @MainActor
    private func finalizeDownloadFailure(taskId: Int, episodeId: UUID?, error: Error) {
        recordDownloadFailure(taskId: taskId, episodeId: episodeId, error: error, isRetryable: true)
    }

    /// Applies a failed attempt to `download`. Returns true when it was re-queued for
    /// a quick backoff retry (retryable, fewer than 3 attempts so far). Otherwise the
    /// download is marked failed: retryable failures cool down for `cooldown`, and
    /// non-retryable ones block automatic retries (`retryCount = -1`).
    @discardableResult
    static func applyFailureState(
        to download: Download,
        error: Error,
        isRetryable: Bool,
        cooldown: TimeInterval,
        now: Date = Date()
    ) -> Bool {
        // A PinePods stream URL carries the API key; keep it out of stored errors.
        download.lastError = PinePodsRedactor.redact(error.localizedDescription)
        download.lastErrorDate = now
        download.taskIdentifier = 0

        if isRetryable && download.retryCount < 3 {
            download.retryCount += 1
            download.status = "queued"
            download.nextAutoRetryAt = nil
            return true
        }

        download.status = "failed"
        download.nextAutoRetryAt = isRetryable ? now.addingTimeInterval(cooldown) : nil
        if !isRetryable {
            download.retryCount = -1
        }
        return false
    }

    /// Shared failure handling: retryable failures re-queue with exponential backoff
    /// (up to 3 attempts), then cool down for `automaticRetryCooldown`; non-retryable
    /// failures block automatic retries (`retryCount = -1`).
    @MainActor
    private func recordDownloadFailure(taskId: Int, episodeId: UUID?, error: Error, isRetryable: Bool) {
        let (resolvedEpisodeId, resolvedEpisode): (UUID?, Episode?) = {
            if let episodeId {
                return (episodeId, fetchEpisode(episodeId))
            }
            return resolveEpisodeForTask(taskId)
        }()
        guard let episode = resolvedEpisode,
              let download = episode.download else {
            #if DEBUG
            print("❌ Episode not found for failed task \(taskId)")
            #endif
            return
        }

        let requeued = Self.applyFailureState(
            to: download,
            error: error,
            isRetryable: isRetryable,
            cooldown: automaticRetryCooldown
        )
        do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }

        if requeued {

            let delay = pow(2.0, Double(download.retryCount))  // 2s, 4s, 8s

            #if DEBUG
            print("⚠️ Download failed, retrying in \(Int(delay))s (attempt \(download.retryCount)/3): \(episode.title ?? "Unknown")")
            #endif

            if let episodeId = resolvedEpisodeId {
                activeDownloads.removeValue(forKey: episodeId)
                clearProgressTracking(for: episodeId)
            }
            taskEpisodeMap.removeValue(forKey: taskId)

            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                Task { @MainActor in
                    guard let episodeId = resolvedEpisodeId,
                          let refreshedEpisode = self.fetchEpisode(episodeId),
                          let refreshedDownload = refreshedEpisode.download,
                          refreshedDownload.status == "queued",
                          refreshedEpisode.localFileURL == nil else {
                        return
                    }

                    self.enqueueDownload(
                        episodeId,
                        priority: self.queuePriority(for: refreshedDownload.downloadSource)
                    )
                    self.startNextQueuedDownload()
                }
            }
        } else {
            if let episodeId = resolvedEpisodeId {
                activeDownloads.removeValue(forKey: episodeId)
                clearProgressTracking(for: episodeId)
            }
            taskEpisodeMap.removeValue(forKey: taskId)
            startNextQueuedDownload()
            reconcileProtectedReadinessDownloads(reason: "download-error")

            if isRetryable, let retryAt = download.nextAutoRetryAt {
                #if DEBUG
                print("⚠️ Download failed, cooling down until \(retryAt): \(episode.title ?? "Unknown") - \(error.localizedDescription)")
                #endif
            } else {
                #if DEBUG
                print("❌ Download failed permanently: \(episode.title ?? "Unknown") - \(error.localizedDescription)")
                #endif
            }
        }
    }

    @MainActor
    private func resolveEpisodeForTask(_ taskId: Int) -> (UUID?, Episode?) {
        if let episodeId = taskEpisodeMap[taskId] {
            return (episodeId, fetchEpisode(episodeId))
        }

        let request = NSFetchRequest<Download>(entityName: "Download")
        request.predicate = NSPredicate(
            format: "taskIdentifier == %d AND status == %@",
            taskId,
            "downloading"
        )
        request.fetchLimit = 1
        request.sortDescriptors = [
            NSSortDescriptor(key: "startedAt", ascending: false),
            NSSortDescriptor(key: "queuedAt", ascending: false)
        ]
        let episode = (try? context.fetch(request))?.first?.episode
        return (episode?.id, episode)
    }

    private func schedulePostCompletionWork(
        episodeObjectID: NSManagedObjectID,
        podcastObjectID: NSManagedObjectID?,
        downloadSource: String?,
        keepLatestCount: Int
    ) {
        Task.detached(priority: .background) {
            await Self.enqueueWatchSyncIfNeeded(episodeObjectID: episodeObjectID)
            await Self.enqueuePlaylistWatchSyncIfNeeded(episodeObjectID: episodeObjectID)

            await Self.performBackgroundPostCompletionCleanup(
                podcastObjectID: podcastObjectID,
                downloadSource: downloadSource,
                keepLatestCount: keepLatestCount
            )
        }
    }

    private static func enqueueWatchSyncIfNeeded(episodeObjectID: NSManagedObjectID) async {
        guard FeatureFlags.watchSyncEnabled else { return }

        await MainActor.run {
            let context = PersistenceController.shared.viewContext
            guard let episode = try? context.existingObject(with: episodeObjectID) as? Episode,
                  episode.localFileURL != nil else {
                return
            }

            // Two independent reasons a freshly-downloaded episode may need to sync:
            //   1. Subscribed-podcast auto-sync (On Deck / Continue Listening) — opt-in
            //      via the syncSubscribedPodcastsToWatch preference.
            //   2. Membership in a "Sync to Watch" playlist — its own opt-in (the
            //      playlist's syncToWatch flag), independent of the podcast preference.
            // The playlist check uses the capped synced set so we never enqueue an
            // episode past the user's per-playlist limit (which the Watch would then
            // prune, causing re-send churn).
            let podcastAutoSyncEnabled = UserDefaults.standard.bool(forKey: AppPreferenceKey.syncSubscribedPodcastsToWatch)
            let subscribedAutoSync = podcastAutoSyncEnabled && (episode.podcast?.subscribed != nil)
            let inSyncPlaylist = WatchSyncCoordinator.isEpisodeInCappedSyncToWatchPlaylist(episode, in: context)

            guard subscribedAutoSync || inSyncPlaylist else { return }

            #if DEBUG
            print("📲 Auto-syncing episode to Watch: \(episode.title ?? "Unknown")")
            #endif
            // On deck prioritized-transfer logic retired with OnDeckService.
            // All auto-download-finished episodes enqueue through the standard
            // watch transfer path (plan §6). enqueueEpisodeTransfer re-checks
            // eligibility internally before queuing.
            WatchSyncCoordinator.shared.enqueueEpisodeTransfer(for: episode)
        }
    }

    /// Transfers a just-downloaded episode to the Watch when it belongs to a
    /// playlist the user marked "Sync to Watch". Distinct from
    /// `enqueueWatchSyncIfNeeded`, which only covers subscribed-podcast auto-sync;
    /// here the trigger is playlist membership, so it applies regardless of
    /// subscription state or the auto-sync preference.
    private static func enqueuePlaylistWatchSyncIfNeeded(episodeObjectID: NSManagedObjectID) async {
        guard FeatureFlags.watchSyncEnabled else { return }

        await MainActor.run {
            let context = PersistenceController.shared.viewContext
            guard let episode = try? context.existingObject(with: episodeObjectID) as? Episode,
                  episode.localFileURL != nil else {
                return
            }

            // Membership in any syncToWatch playlist — via the episode directly or
            // via a whole-show playlist item for the episode's podcast.
            let episodeItems = (episode.playlistItems as? Set<PlaylistItem>) ?? []
            let showItems = (episode.podcast?.playlistItems as? Set<PlaylistItem>) ?? []
            let inSyncedPlaylist = episodeItems.contains { $0.playlist?.syncToWatch == true }
                || showItems.contains { $0.playlist?.syncToWatch == true }
            guard inSyncedPlaylist else { return }

            #if DEBUG
            print("📲 Auto-syncing synced-playlist episode to Watch: \(episode.title ?? "Unknown")")
            #endif
            WatchSyncCoordinator.shared.enqueueEpisodeTransfer(for: episode)
        }
    }

    private static func performBackgroundPostCompletionCleanup(
        podcastObjectID: NSManagedObjectID?,
        downloadSource: String?,
        keepLatestCount: Int
    ) async {
        guard downloadSource == "auto-cache" || downloadSource == "auto-new" else {
            _ = await StorageService.shared.enforceMaxStorageLimitAwaiting(
                container: PersistenceController.shared.container
            )
            return
        }

        do {
            try await PersistenceController.shared.performBackgroundTask(name: "download-post-cleanup") { context in
                if downloadSource == "auto-new",
                   let podcastObjectID {
                    Self.trimAutoNewDownloadsInBackground(
                        context: context,
                        podcastObjectID: podcastObjectID,
                        keepLatest: keepLatestCount
                    )
                }
            }
        } catch {
            #if DEBUG
            print("⚠️ Post-download cleanup failed: \(error.localizedDescription)")
            #endif
        }

        _ = await StorageService.shared.enforceMaxStorageLimitAwaiting(
            container: PersistenceController.shared.container
        )
    }

    private static func trimAutoNewDownloadsInBackground(
        context: NSManagedObjectContext,
        podcastObjectID: NSManagedObjectID,
        keepLatest: Int
    ) {
        guard keepLatest > 0,
              let podcast = try? context.existingObject(with: podcastObjectID) as? Podcast else {
            return
        }

        let request = NSFetchRequest<Download>(entityName: "Download")
        request.predicate = NSPredicate(
            format: "downloadSource == %@ AND status == %@ AND episode.podcast == %@",
            "auto-new",
            "completed",
            podcast
        )
        guard let downloads = try? context.fetch(request), !downloads.isEmpty else { return }

        let targetIds = Set(
            targetEpisodeIDsForBackgroundTrim(podcast: podcast, keepLatest: keepLatest)
        )
        let protectedEpisodeIDs = StorageService.shared.protectedReadinessEpisodeIDs(
            context: context,
            referenceDate: Date()
        )
        let fileManager = FileManager.default

        for download in downloads {
            guard let episode = download.episode,
                  let episodeId = episode.id else { continue }
            if targetIds.contains(episodeId) || protectedEpisodeIDs.contains(episode.objectID) { continue }

            if let localPath = episode.localFileURL {
                let absoluteURL = StorageService.shared.resolvePodcastStoredPath(localPath)
                let existingURL = StorageService.shared.existingPodcastFileURL(for: localPath) ?? absoluteURL
                if fileManager.fileExists(atPath: existingURL.path) {
                    try? fileManager.removeItem(at: existingURL)
                    #if DEBUG
                    print("📥 Deleted file: \(existingURL.lastPathComponent)")
                    #endif
                }
            }

            episode.localFileURL = nil
            _ = EpisodeWatchSyncPolicy.handleLocalFileUnavailable(
                for: episode,
                clearLocalFileURL: false
            )
            context.delete(download)
            #if DEBUG
            print("📥 Deleted download: \(episode.title ?? "Unknown")")
            #endif
        }

        do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
    }

    private static func targetEpisodeIDsForBackgroundTrim(podcast: Podcast, keepLatest: Int) -> [UUID] {
        let recentReleaseCutoff = NewEpisodesPolicy.cutoffDate()
        let episodes = orderedEpisodesForBackgroundTrim(podcast)
        let filtered = episodes.filter { episode in
            guard episode.id != nil else { return false }
            guard episode.isNew, !episode.isPlayed else { return false }
            guard NewEpisodesPolicy.isRecentRelease(episode, cutoffDate: recentReleaseCutoff) else { return false }
            return true
        }

        return Array(filtered.prefix(keepLatest).compactMap(\.id))
    }

    private static func orderedEpisodesForBackgroundTrim(_ podcast: Podcast) -> [Episode] {
        PodcastEpisodeOrdering.orderedEpisodes(for: podcast)
    }

    /// Update download progress.
    /// The in-memory value (`activeDownloads`) updates on every 5% bucket; Core Data
    /// is written at most every 25% (the persisted value is only read on relaunch to
    /// resume tracking a live background task), and on completion/failure elsewhere.
    private func updateDownloadProgress(
        _ episodeId: UUID,
        _ progress: Double,
        _ bytesDownloaded: Int64,
        _ bytesTotal: Int64,
        forcePersist: Bool = false
    ) {
        let bucket = Self.progressBucket(for: progress)

        guard forcePersist || persistedProgressBuckets[episodeId] != bucket else {
            return
        }

        persistedProgressBuckets[episodeId] = bucket
        activeDownloads[episodeId] = DownloadProgress(
            episodeId: episodeId,
            progress: progress,
            bytesDownloaded: bytesDownloaded,
            bytesTotal: bytesTotal
        )

        let quarter = bucket / 5
        guard forcePersist || persistedProgressQuarters[episodeId, default: 0] != quarter else {
            return
        }
        persistedProgressQuarters[episodeId] = quarter

        guard let episode = fetchEpisode(episodeId),
              let download = episode.download else {
            return
        }

        download.progress = progress
        download.bytesDownloaded = bytesDownloaded
        download.bytesTotal = bytesTotal

        do { try context.save() } catch { logDownload.error("Core Data save failed: \(error)") }
    }

    private nonisolated static func progressBucket(for progress: Double) -> Int {
        min(20, max(0, Int((progress * 100).rounded(.down) / 5)))
    }

    private func clearProgressTracking(for episodeId: UUID) {
        persistedProgressBuckets.removeValue(forKey: episodeId)
        persistedProgressQuarters.removeValue(forKey: episodeId)
    }

    /// Check if there's enough storage space for download
    private func hasEnoughSpace(for episode: Episode) -> Bool {
        guard let bytesRequired = episode.enclosureLength as Int64?,
              bytesRequired > 0 else {
            return true  // Unknown size, allow download
        }

        let availableSpace = getAvailableSpace()
        let buffer: Int64 = 100_000_000  // 100MB safety margin

        return availableSpace > (bytesRequired + buffer)
    }

    /// Get available disk space
    private func getAvailableSpace() -> Int64 {
        let fileURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

        do {
            let attributes = try FileManager.default.attributesOfFileSystem(forPath: fileURL.path)
            if let freeSpace = attributes[.systemFreeSize] as? Int64 {
                return freeSpace
            }
        } catch {
            #if DEBUG
            print("⚠️ Could not determine free space: \(error)")
            #endif
        }

        return Int64.max  // Allow if check fails
    }

    /// Check if error is retryable
    private func isErrorRetryable(_ error: NSError) -> Bool {
        // Network errors are retryable
        if error.domain == NSURLErrorDomain {
            switch error.code {
            case NSURLErrorTimedOut,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet,
                 NSURLErrorDataNotAllowed:  // Cellular data disabled
                return true
            default:
                return false
            }
        }
        return false
    }
}

// MARK: - URLSessionDownloadDelegate

extension PodcastDownloadManager: URLSessionDownloadDelegate {

    /// Download completed - CRITICAL: 30-second window to move file!
    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {

        let taskId = downloadTask.taskIdentifier
        let fromPinePodsServer = PinePodsAdSkipCoordinator.isServerStreamURL(downloadTask.originalRequest?.url)
        let moveStartTime = Date()
        let parsedEpisodeId = UUID(uuidString: downloadTask.taskDescription?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")

        // An HTTP error page, captive-portal page or truncated body is not audio:
        // discard it and record a retryable failure instead of saving it as the episode.
        let downloadedSize = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value
        let expectedLength: Int64 = {
            // Only look up the feed's stated size when the file is small enough to matter.
            guard let downloadedSize, downloadedSize < Self.implausiblySmallDownloadBytes,
                  let parsedEpisodeId else { return 0 }
            return resolveExpectedLength(episodeId: parsedEpisodeId)
        }()
        if let rejection = Self.downloadRejectionReason(
            response: downloadTask.response,
            downloadedBytes: downloadedSize,
            expectedLength: expectedLength
        ) {
            try? FileManager.default.removeItem(at: location)
            logDownload.error("Discarded download for task \(taskId): \(rejection, privacy: .public)")
            Task { @MainActor in
                self.recordDownloadFailure(
                    taskId: taskId,
                    episodeId: parsedEpisodeId,
                    error: DownloadError.invalidResponse(rejection),
                    isRetryable: true
                )
            }
            return
        }

        // Must complete quickly - system will delete temp file after ~30 seconds
        #if DEBUG
        print("📥 Download finished, moving file (task \(taskId))...")
        #endif
        let finalURL: URL? = {
            guard let taskDescription = downloadTask.taskDescription?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !taskDescription.isEmpty else {
                return resolveDownloadDestination(taskId: taskId)
            }

            // Current format: UUID string for the episode ID.
            if let episodeId = UUID(uuidString: taskDescription) {
                return resolveDownloadDestination(episodeId: episodeId)
            }

            // Legacy format: absolute path.
            if taskDescription.hasPrefix("/") {
                return URL(fileURLWithPath: taskDescription)
            }

            // Fallback for unexpected/older formats.
            return resolveDownloadDestination(taskId: taskId)
        }()

        guard let destinationURL = finalURL else {
            Task { @MainActor in
                #if DEBUG
                print("❌ Episode not found or invalid destination for task \(taskId)")
                #endif
            }
            return
        }

        let fileManager = FileManager.default
        do {
            let destinationDir = destinationURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: destinationDir, withIntermediateDirectories: true)

            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }

            try fileManager.moveItem(at: location, to: destinationURL)
            do {
                try StorageService.shared.setExcludedFromBackup(for: destinationURL)
            } catch {
                #if DEBUG
                print("⚠️ Failed to exclude podcast file from backup: \(destinationURL.path) - \(error.localizedDescription)")
                #endif
            }

            let moveTime = Date().timeIntervalSince(moveStartTime)
            #if DEBUG
            print("✅ File moved in \(String(format: "%.3f", moveTime))s: \(destinationURL.lastPathComponent)")
            #endif

            Task { @MainActor in
                self.finalizeDownloadSuccess(taskId: taskId, episodeId: parsedEpisodeId, finalURL: destinationURL,
                                             fromPinePodsServer: fromPinePodsServer)
            }
        } catch {
            #if DEBUG
            print("❌ File move failed: \(error)")
            #endif

            Task { @MainActor in
                self.finalizeDownloadFailure(taskId: taskId, episodeId: parsedEpisodeId, error: error)
            }
        }
    }

    /// Progress updates
    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {

        guard totalBytesExpectedToWrite > 0 else { return }

        let taskId = downloadTask.taskIdentifier
        let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)

        // Only hop to the main actor when the 5% bucket changes.
        let bucket = Self.progressBucket(for: progress)
        let changed = lastReportedBucketByTask.withLock { buckets -> Bool in
            guard buckets[taskId] != bucket else { return false }
            buckets[taskId] = bucket
            return true
        }
        guard changed else { return }

        Task { @MainActor in
            guard let episodeId = self.taskEpisodeMap[taskId] else { return }
            self.updateDownloadProgress(
                episodeId,
                progress,
                totalBytesWritten,
                totalBytesExpectedToWrite
            )
        }
    }

    /// Task completed with error
    nonisolated func urlSession(_ session: URLSession,
                                task: URLSessionTask,
                                didCompleteWithError error: Error?) {

        let taskId = task.taskIdentifier
        lastReportedBucketByTask.withLock { _ = $0.removeValue(forKey: taskId) }

        guard let error = error else { return }

        Task { @MainActor in
            let (resolvedEpisodeId, resolvedEpisode) = self.resolveEpisodeForTask(taskId)
            guard let episode = resolvedEpisode,
                  let download = episode.download else {
                return
            }

            let nsError = error as NSError

            // User-initiated cancellation should remain cancelled, not failed/retried.
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                if download.status != "cancelled" {
                    download.status = "cancelled"
                    download.nextAutoRetryAt = nil
                    download.lastError = nil
                    download.lastErrorDate = nil
                }
                download.taskIdentifier = 0
                do { try self.context.save() } catch { logDownload.error("Core Data save failed: \(error)") }

                if let episodeId = resolvedEpisodeId {
                    self.activeDownloads.removeValue(forKey: episodeId)
                    self.clearProgressTracking(for: episodeId)
                }
                self.taskEpisodeMap.removeValue(forKey: taskId)
                self.startNextQueuedDownload()
                return
            }

            self.recordDownloadFailure(
                taskId: taskId,
                episodeId: resolvedEpisodeId,
                error: error,
                isRetryable: self.isErrorRetryable(nsError)
            )
        }
    }
}

// MARK: - URLSessionDelegate

extension PodcastDownloadManager: URLSessionDelegate {

    /// Background events finished - kick Watch sync pump, then call completion handler.
    /// Individual download completions enqueue episodes via Task.detached, which may not
    /// have completed by the time this fires. The pump kick ensures queued transfers are
    /// submitted to WCSession before iOS suspends the app.
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        #if DEBUG
        print("🎉 All background downloads completed")
        #endif

        DispatchQueue.main.async {
            if FeatureFlags.watchSyncEnabled {
                WatchSyncCoordinator.shared.requestTransferPump(reason: "backgroundDownloadsComplete")
                AppDelegate.scheduleNextWatchSyncPump()
            }

            if let completionHandler = self.backgroundCompletionHandler {
                completionHandler()
                self.backgroundCompletionHandler = nil
            }
        }
    }
}
