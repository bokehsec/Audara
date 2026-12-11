import Foundation
import CoreData
import os

private let logStorage = Logger(subsystem: "com.audara.app", category: "storage")

struct StorageBreakdown: Sendable {
    let podcasts: Int64
    let audiobooks: Int64
    let segments: Int64

    var total: Int64 { podcasts + audiobooks + segments }
}

struct PodcastStorageBucket: Sendable {
    let bytes: Int64
    let fileCount: Int

    static let empty = PodcastStorageBucket(bytes: 0, fileCount: 0)
}

struct PodcastStorageDashboardSnapshot: Sendable {
    let autoNew: PodcastStorageBucket
    let autoCache: PodcastStorageBucket
    let manual: PodcastStorageBucket
    let untracked: PodcastStorageBucket
    let audiobooksBytes: Int64
    let segmentsBytes: Int64

    var totalPodcastsBytes: Int64 {
        autoNew.bytes + autoCache.bytes + manual.bytes + untracked.bytes
    }

    var totalPodcastFileCount: Int {
        autoNew.fileCount + autoCache.fileCount + manual.fileCount + untracked.fileCount
    }

    var totalBytes: Int64 {
        totalPodcastsBytes + audiobooksBytes + segmentsBytes
    }

    static let empty = PodcastStorageDashboardSnapshot(
        autoNew: .empty,
        autoCache: .empty,
        manual: .empty,
        untracked: .empty,
        audiobooksBytes: 0,
        segmentsBytes: 0
    )
}

struct PodcastOrphanCleanupResult: Sendable {
    let deletedCount: Int
    let freedBytes: Int64

    static let empty = PodcastOrphanCleanupResult(deletedCount: 0, freedBytes: 0)
}

struct PodcastStorageMaintenanceResult {
    let didRunMaintenance: Bool
    let didRunOrphanScan: Bool
    let autoCacheEvictions: Int
    let hardCapBytesFreed: Int64
    let orphanFilesDeleted: Int
    let orphanBytesFreed: Int64

    static let skipped = PodcastStorageMaintenanceResult(
        didRunMaintenance: false,
        didRunOrphanScan: false,
        autoCacheEvictions: 0,
        hardCapBytesFreed: 0,
        orphanFilesDeleted: 0,
        orphanBytesFreed: 0
    )
}

final class StorageService: @unchecked Sendable {
    static let shared = StorageService()
    private init() {}

    static let podcastStorageMaintenanceInterval: TimeInterval = 15 * 60
    static let podcastStorageOrphanScanInterval: TimeInterval = 7 * 24 * 60 * 60
    static let lastPodcastStorageMaintenanceAtKey = "podcastStorageMaintenance.lastRunAt"
    static let lastPodcastOrphanScanAtKey = "podcastStorageMaintenance.lastOrphanScanAt"
    static let podcastBackupExclusionMigrationVersion = 1
    static let podcastBackupExclusionMigrationVersionKey = "podcastStorageMaintenance.backupExclusionMigrationVersion"

    var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var appSupportURL: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func segmentsDir(for audiobookId: UUID) -> URL {
        let dir = appSupportURL.appendingPathComponent("Segments").appendingPathComponent(audiobookId.uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func audiobooksDir() -> URL {
        let dir = appSupportURL.appendingPathComponent("Audiobooks")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Podcast Storage

    func podcastsDir() -> URL {
        let dir = appSupportURL.appendingPathComponent("Podcasts")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func episodesDir(for podcastId: UUID) -> URL {
        let dir = podcastsDir().appendingPathComponent(podcastId.uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func legacyPodcastsDir() -> URL {
        documentsURL.appendingPathComponent("Podcasts")
    }

    func episodeFileURL(for episode: Episode) -> URL? {
        guard let podcast = episode.podcast,
              let podcastId = podcast.id,
              let episodeId = episode.id else {
            return nil
        }

        // Determine file extension from MIME type or enclosure URL
        let ext: String
        if let enclosureType = episode.enclosureType {
            ext = extensionFromMimeType(enclosureType)
        } else if let enclosureURL = episode.enclosureURL,
                  let url = URL(string: enclosureURL) {
            ext = url.pathExtension.isEmpty ? "mp3" : url.pathExtension
        } else {
            ext = "mp3"  // Default fallback
        }

        // Use episode.id (our own UUID) as the filename — guaranteed unique across all
        // episodes regardless of feed GUID collisions (some feeds reuse GUIDs).
        let fileName = "\(episodeId.uuidString).\(ext)"
        return episodesDir(for: podcastId).appendingPathComponent(fileName)
    }

    func setExcludedFromBackup(for fileURL: URL) throws {
        var fileURL = fileURL
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try fileURL.setResourceValues(resourceValues)
    }

    @discardableResult
    func excludeExistingPodcastFilesFromBackupIfNeeded(
        defaults: UserDefaults = .standard,
        referenceDate: Date = Date()
    ) async -> Int {
        guard defaults.integer(forKey: Self.podcastBackupExclusionMigrationVersionKey) < Self.podcastBackupExclusionMigrationVersion else {
            return 0
        }

        var updatedCount = 0
        var failureCount = 0

        for podcastsRoot in podcastRootDirectories() {
            for file in regularFiles(at: podcastsRoot) {
                do {
                    let values = try file.url.resourceValues(forKeys: [.isExcludedFromBackupKey])
                    guard values.isExcludedFromBackup != true else { continue }
                    try setExcludedFromBackup(for: file.url)
                    updatedCount += 1
                } catch {
                    failureCount += 1
                    logStorage.error("⚠️ Failed to exclude podcast file from backup: \(file.url.path, privacy: .public) — \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        if failureCount == 0 {
            defaults.set(Self.podcastBackupExclusionMigrationVersion, forKey: Self.podcastBackupExclusionMigrationVersionKey)
        } else {
            defaults.removeObject(forKey: Self.podcastBackupExclusionMigrationVersionKey)
        }

        if updatedCount > 0 {
            logStorage.info("📦 Excluded \(updatedCount) podcast file(s) from backup at \(referenceDate.formatted(date: .abbreviated, time: .standard))")
        }
        if failureCount > 0 {
            logStorage.warning("⚠️ Podcast backup-exclusion migration had \(failureCount) failure(s); will retry later")
        }

        return updatedCount
    }

    private func extensionFromMimeType(_ mimeType: String) -> String {
        switch mimeType.lowercased() {
        case "audio/mpeg", "audio/mp3":
            return "mp3"
        case "audio/mp4", "audio/m4a", "audio/x-m4a":
            return "m4a"
        case "audio/aac":
            return "aac"
        case "audio/ogg":
            return "ogg"
        case "audio/wav", "audio/wave":
            return "wav"
        case "audio/flac":
            return "flac"
        default:
            return "mp3"  // Default to mp3 for unknown types
        }
    }

    func mirrorURL(for original: URL, audiobookId: UUID) -> URL {
        let ext = original.pathExtension.isEmpty ? "dat" : original.pathExtension
        let fileName = "original.\(ext)"
        let dir = audiobooksDir().appendingPathComponent(audiobookId.uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(fileName)
    }

    func resolve(relativePath: String) -> URL {
        // Prefer Application Support as the base for relative paths
        return appSupportURL.appendingPathComponent(relativePath)
    }

    /// Resolve a stored podcast file path to an absolute URL.
    /// Supports both absolute legacy paths and current relative paths.
    func resolvePodcastStoredPath(_ storedPath: String) -> URL {
        if storedPath.hasPrefix("/") {
            return URL(fileURLWithPath: storedPath)
        }
        return resolve(relativePath: storedPath)
    }

    /// Locate an existing podcast file for the stored path across legacy/current layouts.
    /// Returns nil if no file exists.
    func existingPodcastFileURL(for storedPath: String) -> URL? {
        let fm = FileManager.default

        if storedPath.hasPrefix("/") {
            let absoluteURL = URL(fileURLWithPath: storedPath)
            if fm.fileExists(atPath: absoluteURL.path) {
                return absoluteURL
            }
            return rebaseToCurrentDocumentsIfPossible(absoluteURL)
        }

        let appSupportCandidate = resolve(relativePath: storedPath)
        if fm.fileExists(atPath: appSupportCandidate.path) {
            return appSupportCandidate
        }

        let documentsCandidate = resolveDocuments(relativePath: storedPath)
        if fm.fileExists(atPath: documentsCandidate.path) {
            return documentsCandidate
        }

        return nil
    }

    /// Parse the episode UUID embedded in the stored podcast path filename.
    /// Expected format: <episode-uuid>.<ext>
    func episodeUUIDFromStoredPodcastPath(_ storedPath: String) -> UUID? {
        let normalizedPath = storedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPath.isEmpty else { return nil }

        let fileName = URL(fileURLWithPath: normalizedPath).deletingPathExtension().lastPathComponent
        return UUID(uuidString: fileName)
    }

    /// One-time repair for incorrect episode file mappings.
    /// Clears localFileURL when the filename UUID doesn't match Episode.id.
    @discardableResult
    func repairMismatchedEpisodePaths(context: NSManagedObjectContext) -> Int {
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "localFileURL != nil")
        guard let episodes = try? context.fetch(request), !episodes.isEmpty else { return 0 }

        var repaired = 0
        for episode in episodes {
            guard let episodeId = episode.id,
                  let storedPath = episode.localFileURL else { continue }

            guard let fileEpisodeId = episodeUUIDFromStoredPodcastPath(storedPath) else {
                continue
            }

            if fileEpisodeId != episodeId {
                // Delete the physical file to prevent orphans on disk
                if let fileURL = existingPodcastFileURL(for: storedPath) {
                    try? FileManager.default.removeItem(at: fileURL)
                    logStorage.info("🗑️ Deleted orphan file for mismatch repair: \(fileURL.lastPathComponent)")
                }
                episode.localFileURL = nil
                _ = EpisodeWatchSyncPolicy.handleLocalFileUnavailable(
                    for: episode,
                    clearLocalFileURL: false
                )
                if let download = episode.download, download.status == "completed" {
                    download.status = "failed"
                    download.lastError = "Mismatched local file mapping repaired"
                    download.lastErrorDate = Date()
                    download.taskIdentifier = 0
                }
                repaired += 1
            }
        }

        guard repaired > 0 else { return 0 }

        do {
            try context.save()
            #if DEBUG
            print("📥 Repaired \(repaired) mismatched episode local file path(s)")
            #endif
        } catch {
            #if DEBUG
            print("⚠️ Failed to repair mismatched episode paths: \(error.localizedDescription)")
            #endif
        }

        return repaired
    }

    func resolveSegmentPath(_ relativePath: String) -> URL? {
        // Try Application Support first (preferred location for segments)
        let appSupportURL = appSupportURL.appendingPathComponent(relativePath)
        if FileManager.default.fileExists(atPath: appSupportURL.path) {
            return appSupportURL
        }

        // Fallback to Documents (legacy/fallback location)
        let documentsURL = documentsURL.appendingPathComponent(relativePath)
        if FileManager.default.fileExists(atPath: documentsURL.path) {
            return documentsURL
        }

        return nil
    }

    func makeRelative(_ url: URL) -> String? {
        let base = appSupportURL.path
        let p = url.path
        guard p.hasPrefix(base) else { return nil }
        let start = p.index(p.startIndex, offsetBy: base.count)
        return String(p[start...].trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    // Documents-based helpers for current on-disk layout
    func resolveDocuments(relativePath: String) -> URL {
        documentsURL.appendingPathComponent(relativePath)
    }

    func makeDocumentsRelative(_ url: URL) -> String? {
        let base = documentsURL.path
        let p = url.path
        guard p.hasPrefix(base) else { return nil }
        let start = p.index(p.startIndex, offsetBy: base.count)
        return String(p[start...].trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    // MARK: - Auto-Cache Eviction

    /// Soft eviction is intentionally disabled. Podcast storage is now governed
    /// only by the hard cap plus per-podcast auto-new trimming.
    @discardableResult
    func evictOldEpisodeCache(context: NSManagedObjectContext) -> Int {
        _ = context
        return 0
    }

    /// Episode currently loaded in the player, mirrored here by
    /// `PodcastDownloadManager` so background clean-up can protect it without
    /// touching the main-actor `AudioManager`.
    private let loadedEpisodeIDLock = OSAllocatedUnfairLock<UUID?>(initialState: nil)

    var currentlyLoadedEpisodeID: UUID? {
        get { loadedEpisodeIDLock.withLock { $0 } }
        set { loadedEpisodeIDLock.withLock { $0 = newValue } }
    }

    /// The one set of episodes that storage clean-up (hard-cap eviction and the
    /// post-download auto-new trim) must never delete: Continue Listening, On Deck,
    /// the capped Sync-to-Watch playlist episodes the downloader fetches, every
    /// in-progress downloaded episode, and the episode loaded in the player.
    /// `loadedEpisodeID` overrides the mirrored player state (used by tests).
    func protectedReadinessEpisodeIDs(
        context: NSManagedObjectContext,
        referenceDate: Date = Date(),
        loadedEpisodeID: UUID? = nil
    ) -> Set<NSManagedObjectID> {
        var ids = Set<NSManagedObjectID>()

        if let continueListening = try? HomeFeedPolicy.visiblePodcastContinueListeningEpisodeIDs(
            in: context,
            referenceDate: referenceDate
        ) {
            ids.formUnion(continueListening)
        }

        let visibleOnDeck = SmartPlaylistSystemKey.onDeck.resolveEpisodeIDs(in: context)
        if !visibleOnDeck.isEmpty {
            ids.formUnion(visibleOnDeck)
        }

        ids.formUnion(watchSyncPlaylistReadinessEpisodes(in: context).map(\.objectID))

        let inProgress = NSFetchRequest<NSManagedObjectID>(entityName: "Episode")
        inProgress.resultType = .managedObjectIDResultType
        inProgress.predicate = NSPredicate(format: "currentTime > 0 AND isPlayed == NO AND localFileURL != nil")
        if let inProgressIDs = try? context.fetch(inProgress) {
            ids.formUnion(inProgressIDs)
        }

        if let loadedID = loadedEpisodeID ?? currentlyLoadedEpisodeID {
            let loaded = NSFetchRequest<NSManagedObjectID>(entityName: "Episode")
            loaded.resultType = .managedObjectIDResultType
            loaded.predicate = NSPredicate(format: "id == %@", loadedID as CVarArg)
            loaded.fetchLimit = 1
            if let loadedIDs = try? context.fetch(loaded) {
                ids.formUnion(loadedIDs)
            }
        }

        return ids
    }

    /// Episodes of every `syncToWatch` playlist (manual or smart), capped by the
    /// user's `WatchPlaylistSyncLimit`. The downloader fetches exactly these so they
    /// can transfer to the Watch, and clean-up protects exactly these.
    func watchSyncPlaylistReadinessEpisodes(
        in context: NSManagedObjectContext,
        limit: WatchPlaylistSyncLimit = AppPreferences.watchPlaylistSyncLimit()
    ) -> [Episode] {
        let request = NSFetchRequest<Playlist>(entityName: "Playlist")
        request.predicate = NSPredicate(format: "syncToWatch == YES")
        request.relationshipKeyPathsForPrefetching = ["items", "items.episode", "items.podcast"]
        guard let playlists = try? context.fetch(request) else { return [] }

        var ordered: [Episode] = []
        var seen = Set<NSManagedObjectID>()
        for playlist in playlists {
            for episode in playlist.watchSyncEpisodes(limit: limit, caller: .readiness)
                where seen.insert(episode.objectID).inserted {
                ordered.append(episode)
            }
        }
        return ordered
    }

    func canAcceptAutomaticDownload(
        requiredBytes: Int64,
        container: NSPersistentContainer,
        keepLatestCount: Int,
        referenceDate: Date = Date()
    ) -> Bool {
        guard requiredBytes > 0 else { return true }

        let maxStorageMB = UserDefaults.standard.integer(forKey: "maxStorageMB")
        guard maxStorageMB > 0 else { return true }

        let maxBytes = Int64(maxStorageMB) * 1_000_000
        let backgroundContext = container.newBackgroundContext()
        backgroundContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        backgroundContext.automaticallyMergesChangesFromParent = true

        var canFit = true
        backgroundContext.performAndWait {
            let entries = self.completedPodcastDownloadEntries(
                context: backgroundContext,
                keepLatestCount: keepLatestCount,
                referenceDate: referenceDate
            )
            let totalBytes = entries.reduce(into: Int64(0)) { $0 += $1.fileSize }
            let evictableBytes = entries.reduce(into: Int64(0)) { partial, entry in
                if entry.tier != .nonEvictable {
                    partial += entry.fileSize
                }
            }
            let minimumRetainedBytes = totalBytes - evictableBytes
            canFit = minimumRetainedBytes + requiredBytes <= maxBytes
        }
        return canFit
    }

    // MARK: - Max Storage Enforcement

    /// Enforce the global maximum podcast storage limit across ALL download sources
    /// (auto-cache, auto-new, and manual). Evicts played episodes LRU-first.
    /// Unplayed episodes are never evicted.
    ///
    /// Runs entirely on a background context so it never blocks the main thread.
    /// Pass the persistent container so a private background context can be created.
    @discardableResult
    func enforceMaxStorageLimitAwaiting(container: NSPersistentContainer) async -> Int64 {
        let maxStorageMB = UserDefaults.standard.integer(forKey: "maxStorageMB")
        guard maxStorageMB > 0 else { return 0 } // 0 = unlimited

        let maxBytes: Int64 = Int64(maxStorageMB) * 1_000_000

        let backgroundContext = container.newBackgroundContext()
        backgroundContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        backgroundContext.automaticallyMergesChangesFromParent = true
        backgroundContext.name = "max-storage-enforcement"

        return await backgroundContext.perform {
            let entries = self.completedPodcastDownloadEntries(
                context: backgroundContext,
                keepLatestCount: max(UserDefaults.standard.integer(forKey: "autoDownloadKeepLatestCount"), 1),
                referenceDate: Date()
            )
            let totalSize = entries.reduce(into: Int64(0)) { $0 += $1.fileSize }

            guard totalSize > maxBytes else { return 0 }

            let fm = FileManager.default
            var bytesFreed: Int64 = 0
            let bytesOverLimit = totalSize - maxBytes

            for entry in entries where entry.tier != .nonEvictable {
                guard bytesFreed < bytesOverLimit else { break }

                if fm.fileExists(atPath: entry.fileURL.path) {
                    try? fm.removeItem(at: entry.fileURL)
                }
                entry.episode.localFileURL = nil
                _ = EpisodeWatchSyncPolicy.handleLocalFileUnavailable(
                    for: entry.episode,
                    clearLocalFileURL: false
                )
                backgroundContext.delete(entry.download)
                bytesFreed += entry.fileSize
                #if DEBUG
                print("🗑️ Max-storage evicted: \(entry.episode.title ?? "Unknown") (\(entry.fileSize / 1_000_000)MB)")
                #endif
            }

            if bytesFreed > 0 {
                do { try backgroundContext.save() } catch { logStorage.error("Core Data save failed: \(error)") }
                #if DEBUG
                print("🗑️ Max-storage enforcement freed \(bytesFreed / 1_000_000)MB")
                #endif
            }

            if bytesFreed < bytesOverLimit {
                let nonEvictableBytes = entries.reduce(into: Int64(0)) { partial, entry in
                    if entry.tier == .nonEvictable {
                        partial += entry.fileSize
                    }
                }
                logStorage.warning("⚠️ Podcast storage remains above hard cap after evicting all eligible files; protected bytes retained=\(nonEvictableBytes / 1_000_000)MB")
            }

            return bytesFreed
        }
    }

    func enforceMaxStorageLimit(container: NSPersistentContainer) {
        Task.detached(priority: .background) { [self] in
            _ = await enforceMaxStorageLimitAwaiting(container: container)
        }
    }

    @discardableResult
    func performPodcastStorageMaintenance(
        container: NSPersistentContainer,
        bypassGeneralThrottle: Bool = false,
        allowOrphanScan: Bool = true,
        bypassOrphanScanThrottle: Bool = false,
        referenceDate: Date = Date()
    ) async -> PodcastStorageMaintenanceResult {
        let defaults = UserDefaults.standard
        let shouldRunMaintenance = bypassGeneralThrottle || isPodcastStorageMaintenanceStale(
            defaults: defaults,
            key: Self.lastPodcastStorageMaintenanceAtKey,
            interval: Self.podcastStorageMaintenanceInterval,
            referenceDate: referenceDate
        )
        let shouldRunOrphanScan = allowOrphanScan && (bypassOrphanScanThrottle || isPodcastStorageMaintenanceStale(
            defaults: defaults,
            key: Self.lastPodcastOrphanScanAtKey,
            interval: Self.podcastStorageOrphanScanInterval,
            referenceDate: referenceDate
        ))
        let shouldRunBackupExclusionMigration =
            defaults.integer(forKey: Self.podcastBackupExclusionMigrationVersionKey) < Self.podcastBackupExclusionMigrationVersion

        guard shouldRunMaintenance || shouldRunOrphanScan || shouldRunBackupExclusionMigration else {
            return .skipped
        }

        let autoCacheEvictions = 0
        var hardCapBytesFreed: Int64 = 0
        var orphanFilesDeleted = 0
        var orphanBytesFreed: Int64 = 0

        if shouldRunBackupExclusionMigration {
            _ = await excludeExistingPodcastFilesFromBackupIfNeeded(
                defaults: defaults,
                referenceDate: referenceDate
            )
        }

        if shouldRunMaintenance {
            hardCapBytesFreed = await enforceMaxStorageLimitAwaiting(container: container)
            defaults.set(referenceDate, forKey: Self.lastPodcastStorageMaintenanceAtKey)
        }

        if shouldRunOrphanScan {
            let orphanScanContext = container.newBackgroundContext()
            orphanScanContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
            orphanScanContext.automaticallyMergesChangesFromParent = true
            orphanScanContext.name = "podcast-orphan-scan"

            let orphanCleanup = await orphanScanContext.perform {
                self.deleteOrphanedPodcastFiles(context: orphanScanContext)
            }
            orphanFilesDeleted = orphanCleanup.deletedCount
            orphanBytesFreed = orphanCleanup.freedBytes
            defaults.set(referenceDate, forKey: Self.lastPodcastOrphanScanAtKey)
        }

        return PodcastStorageMaintenanceResult(
            didRunMaintenance: shouldRunMaintenance,
            didRunOrphanScan: shouldRunOrphanScan,
            autoCacheEvictions: autoCacheEvictions,
            hardCapBytesFreed: hardCapBytesFreed,
            orphanFilesDeleted: orphanFilesDeleted,
            orphanBytesFreed: orphanBytesFreed
        )
    }

    /// Compute total bytes used by all downloaded podcast episode files.
    /// Runs on a background context and calls back on the main thread.
    func totalPodcastStorageBytes(container: NSPersistentContainer, completion: @escaping (Int64) -> Void) {
        let backgroundContext = container.newBackgroundContext()
        backgroundContext.perform {
            let request = NSFetchRequest<Download>(entityName: "Download")
            request.predicate = NSPredicate(format: "status == %@", "completed")

            guard let downloads = try? backgroundContext.fetch(request) else {
                DispatchQueue.main.async { completion(0) }
                return
            }

            var total: Int64 = 0
            for download in downloads {
                guard let episode = download.episode,
                      let localPath = episode.localFileURL,
                      let fileURL = self.existingPodcastFileURL(for: localPath) else { continue }
                let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
                total += size
            }
            DispatchQueue.main.async { completion(total) }
        }
    }

    func storageBreakdownOnDisk(completion: @escaping @Sendable (StorageBreakdown) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let podcastsBytes = self.directorySize(at: self.podcastsDir()) + self.directorySize(at: self.legacyPodcastsDir())
            let breakdown = StorageBreakdown(
                podcasts: podcastsBytes,
                audiobooks: self.directorySize(at: self.audiobooksDir()),
                segments: self.directorySize(at: self.appSupportURL.appendingPathComponent("Segments"))
            )
            DispatchQueue.main.async { completion(breakdown) }
        }
    }

    func podcastStorageDashboardSnapshot(container: NSPersistentContainer) async -> PodcastStorageDashboardSnapshot {
        let backgroundContext = container.newBackgroundContext()
        backgroundContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        backgroundContext.automaticallyMergesChangesFromParent = true
        backgroundContext.name = "podcast-storage-dashboard"

        return await backgroundContext.perform {
            let managedFilesByPath = self.completedPodcastDownloadSources(context: backgroundContext)
            var autoNewBytes: Int64 = 0
            var autoNewCount = 0
            var autoCacheBytes: Int64 = 0
            var autoCacheCount = 0
            var manualBytes: Int64 = 0
            var manualCount = 0
            var untrackedBytes: Int64 = 0
            var untrackedCount = 0
            var seenPaths: Set<String> = []

            for root in self.podcastRootDirectories() {
                for file in self.regularFiles(at: root) {
                    let standardizedPath = file.url.standardizedFileURL.path
                    guard seenPaths.insert(standardizedPath).inserted else { continue }

                    switch managedFilesByPath[standardizedPath] {
                    case "auto-new":
                        autoNewBytes += file.size
                        autoNewCount += 1
                    case "auto-cache":
                        autoCacheBytes += file.size
                        autoCacheCount += 1
                    case .some:
                        manualBytes += file.size
                        manualCount += 1
                    case .none:
                        untrackedBytes += file.size
                        untrackedCount += 1
                    }
                }
            }

            return PodcastStorageDashboardSnapshot(
                autoNew: PodcastStorageBucket(bytes: autoNewBytes, fileCount: autoNewCount),
                autoCache: PodcastStorageBucket(bytes: autoCacheBytes, fileCount: autoCacheCount),
                manual: PodcastStorageBucket(bytes: manualBytes, fileCount: manualCount),
                untracked: PodcastStorageBucket(bytes: untrackedBytes, fileCount: untrackedCount),
                audiobooksBytes: self.directorySize(at: self.audiobooksDir()),
                segmentsBytes: self.directorySize(at: self.appSupportURL.appendingPathComponent("Segments"))
            )
        }
    }

    // MARK: - Orphaned File Cleanup

    /// Walk the Podcasts directory on disk and delete any files that have no
    /// corresponding completed Download record with a matching episode.localFileURL.
    /// These orphans are invisible to both eviction systems and accumulate indefinitely.
    @discardableResult
    func deleteOrphanedPodcastFiles(context: NSManagedObjectContext) -> PodcastOrphanCleanupResult {
        let fm = FileManager.default

        // Collect all known file paths from completed Download records
        let request = NSFetchRequest<Download>(entityName: "Download")
        request.predicate = NSPredicate(format: "status == %@ AND episode.localFileURL != nil", "completed")
        let downloads = (try? context.fetch(request)) ?? []

        var knownAbsolutePaths: Set<String> = []
        for download in downloads {
            guard let localPath = download.episode?.localFileURL,
                  let fileURL = existingPodcastFileURL(for: localPath) else { continue }
            knownAbsolutePaths.insert(fileURL.standardizedFileURL.path)
        }

        var deletedCount = 0
        var freedBytes: Int64 = 0

        let now = Date()
        for podcastsRoot in podcastRootDirectories() {
            for file in regularFiles(at: podcastsRoot) {
                let standardized = file.url.standardizedFileURL.path
                if !knownAbsolutePaths.contains(standardized),
                   Self.isOldEnoughForOrphanDeletion(modified: file.modified, now: now) {
                    try? fm.removeItem(at: file.url)
                    deletedCount += 1
                    freedBytes += file.size
                    logStorage.info("🗑️ Deleted orphan podcast file: \(file.url.lastPathComponent) (\(file.size / 1_000_000)MB)")
                }
            }
        }

        if deletedCount > 0 {
            logStorage.info("🗑️ Orphan scan: deleted \(deletedCount) file(s), freed \(freedBytes / 1_000_000)MB")
        }
        return PodcastOrphanCleanupResult(deletedCount: deletedCount, freedBytes: freedBytes)
    }

    /// A download is moved into the podcasts folder a moment before its record is marked
    /// completed, so a file that just arrived can look like an orphan. Only files untouched
    /// for `orphanDeletionGracePeriod` are deleted; unknown dates are kept.
    static let orphanDeletionGracePeriod: TimeInterval = 60 * 60

    nonisolated static func isOldEnoughForOrphanDeletion(modified: Date?, now: Date) -> Bool {
        guard let modified else { return false }
        return now.timeIntervalSince(modified) >= orphanDeletionGracePeriod
    }

    // Repair absolute /Documents paths from a previous app container by rebasing to current Documents
    func rebaseToCurrentDocumentsIfPossible(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let path = url.path
        guard let range = path.range(of: "/Documents/") else { return nil }
        if path.hasPrefix(documentsURL.path) { return nil }
        let suffix = String(path[range.upperBound...])
        let candidate = documentsURL.appendingPathComponent(suffix)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    private func isPodcastStorageMaintenanceStale(
        defaults: UserDefaults,
        key: String,
        interval: TimeInterval,
        referenceDate: Date
    ) -> Bool {
        guard let lastRun = defaults.object(forKey: key) as? Date else {
            return true
        }
        return referenceDate.timeIntervalSince(lastRun) >= interval
    }

    private func podcastRootDirectories() -> [URL] {
        [podcastsDir(), legacyPodcastsDir()]
    }

    private enum PodcastEvictionTier: Int {
        case nonEvictable = 0
        case played = 1
        case unplayedCache = 2
        case autoNewOverflow = 3
        case autoNewRetained = 4
    }

    private struct CompletedPodcastDownloadEntry {
        let download: Download
        let episode: Episode
        let fileURL: URL
        let fileSize: Int64
        let tier: PodcastEvictionTier
        let sortDate: Date
    }

    private func completedPodcastDownloadEntries(
        context: NSManagedObjectContext,
        keepLatestCount: Int,
        referenceDate: Date
    ) -> [CompletedPodcastDownloadEntry] {
        let request = NSFetchRequest<Download>(entityName: "Download")
        request.predicate = NSPredicate(format: "status == %@ AND episode.localFileURL != nil", "completed")
        let downloads = (try? context.fetch(request)) ?? []
        let protectedIDs = protectedReadinessEpisodeIDs(context: context, referenceDate: referenceDate)
        let retainedAutoNewIDs = retainedAutoNewEpisodeIDs(context: context, keepLatestCount: keepLatestCount)

        return downloads.compactMap { download in
            guard let episode = download.episode,
                  let localPath = episode.localFileURL,
                  let fileURL = existingPodcastFileURL(for: localPath) else {
                return nil
            }

            let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
            let tier: PodcastEvictionTier
            if download.downloadSource == "manual" || protectedIDs.contains(episode.objectID) {
                tier = .nonEvictable
            } else if episode.isPlayed {
                tier = .played
            } else if download.downloadSource == "auto-new" {
                tier = retainedAutoNewIDs.contains(episode.objectID) ? .autoNewRetained : .autoNewOverflow
            } else {
                tier = .unplayedCache
            }

            return CompletedPodcastDownloadEntry(
                download: download,
                episode: episode,
                fileURL: fileURL,
                fileSize: fileSize,
                tier: tier,
                sortDate: episode.playedDate ?? download.completedAt ?? .distantPast
            )
        }
        .sorted { lhs, rhs in
            if lhs.tier.rawValue != rhs.tier.rawValue {
                return lhs.tier.rawValue < rhs.tier.rawValue
            }
            if lhs.sortDate != rhs.sortDate {
                return lhs.sortDate < rhs.sortDate
            }
            return (lhs.download.completedAt ?? .distantPast) < (rhs.download.completedAt ?? .distantPast)
        }
    }

    private func retainedAutoNewEpisodeIDs(
        context: NSManagedObjectContext,
        keepLatestCount: Int
    ) -> Set<NSManagedObjectID> {
        guard keepLatestCount > 0 else { return [] }

        let request: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        let podcasts = (try? context.fetch(request)) ?? []
        var retained = Set<NSManagedObjectID>()

        for podcast in podcasts {
            let episodes = orderedEpisodesForStorage(podcast)
            let filtered = episodes.filter { episode in
                guard !episode.isPlayed else { return false }
                guard NewEpisodesPolicy.isRecentRelease(episode, cutoffDate: NewEpisodesPolicy.cutoffDate()) else { return false }
                return episode.download?.status == "completed"
                    && episode.download?.downloadSource == "auto-new"
                    && episode.localFileURL != nil
            }

            retained.formUnion(filtered.prefix(keepLatestCount).map(\.objectID))
        }

        return retained
    }

    private func orderedEpisodesForStorage(_ podcast: Podcast) -> [Episode] {
        PodcastEpisodeOrdering.orderedEpisodes(for: podcast)
    }

    private func completedPodcastDownloadSources(context: NSManagedObjectContext) -> [String: String] {
        let request = NSFetchRequest<Download>(entityName: "Download")
        request.predicate = NSPredicate(format: "status == %@ AND episode.localFileURL != nil", "completed")
        let downloads = (try? context.fetch(request)) ?? []

        var paths: [String: String] = [:]
        for download in downloads {
            guard let localPath = download.episode?.localFileURL,
                  let fileURL = existingPodcastFileURL(for: localPath) else { continue }
            paths[fileURL.standardizedFileURL.path] = download.downloadSource ?? "manual"
        }
        return paths
    }

    private func regularFiles(at root: URL) -> [(url: URL, size: Int64, modified: Date?)] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [(url: URL, size: Int64, modified: Date?)] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { continue }
            files.append((url: url, size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate))
        }
        return files
    }

    private func directorySize(at root: URL) -> Int64 {
        regularFiles(at: root).reduce(into: 0) { partialResult, file in
            partialResult += file.size
        }
    }
}
