import Foundation
import WatchConnectivity
@preconcurrency import CoreData
import UIKit

// MARK: - Episode Sync

extension WatchSyncCoordinator {

    /// Transfer priority for episodes belonging to a `syncToWatch` playlist.
    ///
    /// Marking a playlist "Sync to Watch" is explicit user intent, so these must not rank
    /// below the automatic On Deck / Continue Listening fill (priority 1). They previously
    /// used priority 3, which starved them: with only two transfer slots and an On Deck
    /// backlog that can run to dozens of episodes, a playlist's episodes never reached the
    /// front of the queue and its row sat at "0 of N" indefinitely.
    ///
    /// Set equal to (not above) the On Deck priority so the two lanes interleave — a synced
    /// playlist makes steady progress without wholly displacing On Deck.
    static let playlistEpisodeSyncPriority: Int32 = 1

    /// Resolve an episode's local file to an absolute URL, checking both absolute and relative paths.
    func resolveEpisodeFileURL(for episode: Episode) -> URL? {
        guard let localPath = episode.localFileURL, !localPath.isEmpty else { return nil }
        let fm = FileManager.default
        // Absolute path
        if localPath.hasPrefix("/") {
            let url = URL(fileURLWithPath: localPath)
            if fm.fileExists(atPath: url.path) { return url }
        }
        // Relative path: resolve against Application Support
        let appSupport = StorageService.shared.appSupportURL.appendingPathComponent(localPath)
        if fm.fileExists(atPath: appSupport.path) { return appSupport }
        // Fallback: Documents
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(localPath)
        if fm.fileExists(atPath: docs.path) { return docs }
        return nil
    }

    /// Returns true if the episode qualifies for watch sync (On Deck or Continue Listening).
    ///
    /// This is the single source of truth for episode sync eligibility.
    /// Must be called on @MainActor (viewContext).
    static func isEpisodeEligibleForWatchSync(
        _ episode: Episode,
        in context: NSManagedObjectContext,
        smartEpisodeIDs: Set<NSManagedObjectID>? = nil
    ) -> Bool {
        // On Deck membership is covered by the syncToWatch smart-playlist check below
        // (On Deck is a system smart playlist); the legacy OnDeckItem entity was
        // dropped in SchemaCleanupVersion.

        // 0. Dismissed via the "Remove" swipe. The archive flag is filtered out of
        //    every payload the phone sends the Watch — On Deck (onDeckEntry), Continue
        //    Listening (buildContinueListeningPayload), smart playlists (resolveEpisodes)
        //    and manual playlists (expandedWatchPlaylistEpisodes). Without the same check
        //    here, eligibility disagreed with the authoritative library: an archived but
        //    partly-played episode still passed the Continue Listening branch below, so
        //    the phone kept queuing and re-sending a file the very next library push told
        //    the Watch to prune — a removed episode could reappear on the Watch, and
        //    churn burned battery and bandwidth in the background.
        if episode.isArchivedFromOnDeck {
            return false
        }

        // 1. Continue Listening — must match the same 7-day cutoff used by
        //    buildContinueListeningPayload() so transferred episodes aren't
        //    pruned immediately by the watch's authoritative library.
        let episodeCutoff = Calendar.current.date(
            byAdding: .day, value: -7, to: Date()
        ) ?? .distantPast

        if episode.currentTime > 0,
           !episode.isPlayed,
           (episode.duration == 0 || episode.currentTime < episode.duration * PlaybackCompletionPolicy.podcastCompletionThreshold),
           (episode.playedDate == nil || (episode.playedDate ?? .distantPast) >= episodeCutoff) {
            return true
        }

        // 2. Member of any syncToWatch playlist.
        if let items = episode.playlistItems as? Set<PlaylistItem> {
            if items.contains(where: { $0.playlist?.syncToWatch == true }) {
                return true
            }
        }

        if let showItems = episode.podcast?.playlistItems as? Set<PlaylistItem> {
            if showItems.contains(where: { $0.playlist?.syncToWatch == true }) {
                return true
            }
        }

        if let smartEpisodeIDs {
            return smartEpisodeIDs.contains(episode.objectID)
        }
        if let smartEpisodes = try? syncedSmartPlaylistEpisodes(in: context),
           smartEpisodes.contains(where: { $0.objectID == episode.objectID }) {
            return true
        }

        return false
    }

    /// True when the episode is within the capped synced set of some `syncToWatch`
    /// playlist. Unlike the membership checks in `isEpisodeEligibleForWatchSync`, this
    /// honors the per-playlist `WatchPlaylistSyncLimit`, so it agrees with the readiness
    /// downloader, the transfer queue, and the authoritative library list sent to the
    /// Watch. Use it before enqueuing a single episode (e.g. on download completion) to
    /// avoid transferring past the cap and triggering prune/re-send churn.
    static func isEpisodeInCappedSyncToWatchPlaylist(
        _ episode: Episode,
        in context: NSManagedObjectContext
    ) -> Bool {
        let objectID = episode.objectID
        if let manual = try? syncedManualPlaylistEpisodes(in: context),
           manual.contains(where: { $0.objectID == objectID }) {
            return true
        }
        if let smart = try? syncedSmartPlaylistEpisodes(in: context),
           smart.contains(where: { $0.objectID == objectID }) {
            return true
        }
        return false
    }

    static func syncedManualPlaylistEpisodes(in context: NSManagedObjectContext) throws -> [Episode] {
        let request = NSFetchRequest<Playlist>(entityName: "Playlist")
        request.predicate = NSPredicate(
            format: "syncToWatch == YES AND (kind == nil OR kind == %@)",
            PlaylistKind.manual.rawValue
        )
        request.relationshipKeyPathsForPrefetching = ["items", "items.episode", "items.podcast"]
        let playlists = try context.fetch(request)

        let limit = AppPreferences.watchPlaylistSyncLimit()
        var ordered: [Episode] = []
        var seen = Set<NSManagedObjectID>()
        for playlist in playlists {
            for episode in playlist.watchSyncEpisodes(limit: limit) where seen.insert(episode.objectID).inserted {
                ordered.append(episode)
            }
        }
        return ordered
    }

    static func syncedSmartPlaylistEpisodes(in context: NSManagedObjectContext) throws -> [Episode] {
        let request = NSFetchRequest<Playlist>(entityName: "Playlist")
        request.predicate = NSPredicate(format: "syncToWatch == YES AND kind == %@", PlaylistKind.smart.rawValue)
        let playlists = try context.fetch(request)

        let limit = AppPreferences.watchPlaylistSyncLimit()
        var ordered: [Episode] = []
        var seen = Set<NSManagedObjectID>()
        for playlist in playlists {
            for episode in playlist.watchSyncEpisodes(limit: limit) where seen.insert(episode.objectID).inserted {
                ordered.append(episode)
            }
        }
        return ordered
    }

    /// Recompute episode sync eligibility after syncToWatch playlist changes.
    ///
    /// Episodes whose sync state is "completed" are reset to "idle" so they can be
    /// re-transferred if the watch previously pruned them (e.g. before playlist IDs
    /// were included in the authoritative set). Without this reset, the fast-path in
    /// `enqueueEpisodeTransfer` skips episodes the phone believes are already on the
    /// watch, even though the watch may have deleted them.
    func recomputePlaylistSyncEligibility() {
        guard FeatureFlags.watchSyncEnabled else { return }
        let context = PersistenceController.shared.container.viewContext
        let manualEpisodes = (try? Self.syncedManualPlaylistEpisodes(in: context)) ?? []
        let smartEpisodes = (try? Self.syncedSmartPlaylistEpisodes(in: context)) ?? []
        let smartEpisodeIDs = Set(smartEpisodes.map(\.objectID))
        var seen = Set<NSManagedObjectID>()
        let episodes = (manualEpisodes + smartEpisodes).filter { seen.insert($0.objectID).inserted }

        var didReset = false
        for episode in episodes {
            if episode.localFileURL != nil {
                // Already downloaded on the phone — enqueue (or re-enqueue) for Watch transfer.
                //
                // Only reset a "completed" episode when the Watch is not actually holding
                // the file (onWatch == false). This runs on nearly every library change,
                // including background feed refresh, so resetting unconditionally created
                // an infinite re-send loop: confirmed → reset to idle → re-enqueued →
                // re-transferred → confirmed → … Each pass wiped the completed state the
                // playlist rollup counts, pinning the row at "0 of N" while burning
                // battery and bandwidth re-sending files the Watch already had.
                //
                // `onWatch` is the phone's record of Watch possession: set on confirmation,
                // and cleared by inventory reconciliation when the Watch reports the file
                // gone (see processWatchInventoryReply). That keeps the original intent —
                // re-sending genuinely pruned episodes — without touching the rest.
                if let syncState = episode.watchSyncState,
                   (syncState.state ?? "idle").lowercased() == "completed",
                   !syncState.onWatch {
                    syncState.state = "idle"
                    syncState.updatedAt = Date()
                    didReset = true
                }
                enqueueEpisodeTransfer(for: episode, autoPriority: Self.playlistEpisodeSyncPriority, context: context, smartEpisodeIDs: smartEpisodeIDs)
            } else {
                // Not downloaded yet. "Sync this playlist" means the whole playlist
                // ends up on the Watch, so kick off a phone-side download. When it
                // finishes, the download-completion hook re-enqueues it for transfer
                // (see PodcastDownloadManager.enqueuePlaylistWatchSyncIfNeeded).
                startPhoneDownloadForSyncedPlaylistEpisode(episode)
            }
        }

        if didReset {
            do { try context.save() } catch { logSync.error("recomputePlaylistSyncEligibility save failed: \(error)") }
        }
    }

    /// Kicks off a phone-side download for an episode that belongs to a syncToWatch
    /// playlist but isn't downloaded yet. Benign "already downloaded / already
    /// downloading" outcomes are ignored — this may be called repeatedly as the
    /// playlist or its played state changes.
    private func startPhoneDownloadForSyncedPlaylistEpisode(_ episode: Episode) {
        // Only downloadable podcast episodes have an enclosure URL; skip anything
        // without one (e.g. already-local imports resolve via localFileURL above).
        guard episode.enclosureURL != nil else { return }
        do {
            try PodcastDownloadManager.shared.downloadEpisode(episode)
            logSync.info("📲 Started phone download for synced-playlist episode \(episode.id?.uuidString ?? "?")")
        } catch DownloadError.alreadyDownloaded, DownloadError.alreadyDownloading {
            // Expected on re-entry; nothing to do.
        } catch {
            logSync.info("📲 Could not start download for synced-playlist episode \(episode.id?.uuidString ?? "?"): \(error.localizedDescription)")
        }
    }

    /// Enqueue an episode for transfer to Apple Watch.
    func enqueueEpisodeTransfer(
        for episode: Episode,
        autoPriority: Int32 = 1,
        context overrideContext: NSManagedObjectContext? = nil,
        smartEpisodeIDs: Set<NSManagedObjectID>? = nil
    ) {
        guard FeatureFlags.watchSyncEnabled else {
            logSync.info("📲 Episode sync skipped: Watch sync disabled by feature flag")
            return
        }

        guard let episodeId = episode.id else {
            logSync.error("📲 ❌ Episode has no id, cannot enqueue transfer")
            return
        }

        guard episode.localFileURL != nil else {
            logSync.error("📲 ❌ Episode \(episodeId) has no localFileURL")
            return
        }

        guard let fileURL = resolveEpisodeFileURL(for: episode) else {
            logSync.error("📲 ❌ Episode \(episodeId) local file not found on disk")
            return
        }

        let context = overrideContext ?? PersistenceController.shared.viewContext

        guard isEpisodeFormatSupportedForWatch(episode, resolvedFileURL: fileURL) else {
            logSync.warning("📲 ⚠️ Episode \(episodeId) uses unsupported format for watch sync, skipping")
            if let syncState = episode.watchSyncState {
                syncState.state = "error"
                syncState.shouldSync = false
                syncState.lastError = "Unsupported audio format for Apple Watch"
                syncState.updatedAt = Date()
                do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
            }
            return
        }

        guard let syncState = episode.getOrCreateWatchSyncState(in: context) else {
            logSync.error("📲 ❌ Failed to create EpisodeWatchSyncState for \(episodeId)")
            return
        }

        // Fast-path: skip expensive checks if episode is already actively syncing.
        let fastPathState = (syncState.state ?? "idle").lowercased()
        if syncState.shouldSync, ["queued", "transferring", "awaitingconfirmation", "completed"].contains(fastPathState) {
            if fastPathState == "queued" {
                requestTransferPump(reason: "enqueueEpisodeTransfer")
            }
            return
        }

        // ── On Deck / Continue Listening eligibility gate ──
        guard Self.isEpisodeEligibleForWatchSync(episode, in: context, smartEpisodeIDs: smartEpisodeIDs) else {
            logSync.info("📲 Episode \(episodeId) skipped: not in On Deck or Continue Listening")
            if syncState.shouldSync {
                syncState.shouldSync = false
                syncState.updatedAt = Date()
                do { try context.save() } catch {
                    logSync.error("📲 ❌ Save failed clearing shouldSync for \(episodeId): \(error.localizedDescription)")
                }
            }
            return
        }

        let currentState = (syncState.state ?? "idle").lowercased()

        // Guard: never re-queue an episode the user explicitly removed from Watch
        if currentState == "removed" {
            logSync.info("📲 Skipping enqueue for episode \(episode.title ?? episodeId.uuidString): user removed from Watch")
            return
        }

        // Already-queued rows are caught in startEpisodeTransfer.
        let fileSize = getFileSize(url: fileURL)
        guard !Self.isEpisodeTooLargeForWatch(fileSize: fileSize) else {
            markEpisodeTooLargeForWatch(syncState, episodeId: episodeId, fileSize: fileSize, context: context)
            return
        }

        let episodeIdString = episodeId.uuidString
        let hasTransferInFlight = hasEpisodeTransferInFlight(episodeIdString)

        // Idempotency guard: avoid duplicate queue rows / duplicate WC transfers for the same episode.
        if currentState == "queued" && syncState.shouldSync {
            requestTransferPump(reason: "enqueueEpisodeTransfer")
            return
        }
        if ["transferring", "awaitingconfirmation"].contains(currentState) || hasTransferInFlight {
            if !syncState.shouldSync {
                syncState.shouldSync = true
                syncState.updatedAt = Date()
                do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
            }
            logSync.info("📲 Episode already active for Watch sync, skipping duplicate enqueue: \(episode.title ?? episodeIdString)")
            return
        }

        if !canEnqueueTransfer(lane: .episode) {
            syncState.shouldSync = true
            syncState.updatedAt = Date()
            do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
            return
        }

        // Enforce queue depth cap for new entries.
        let isAlreadyActive = ["queued", "transferring"].contains(currentState)
        if !isAlreadyActive {
            let depthRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
            depthRequest.predicate = NSPredicate(format: "state IN %@ AND shouldSync == YES", ["queued", "transferring"])
            let currentDepth = (try? context.count(for: depthRequest)) ?? 0
            guard currentDepth < maxQueuedEpisodes else {
                logSync.warning("📲 ⚠️ Episode queue full (\(currentDepth)/\(self.maxQueuedEpisodes)), skipping: \(episode.title ?? episodeId.uuidString)")
                return
            }
        }

        syncState.shouldSync = true
        syncState.state = "queued"
        syncState.progress = 0.0
        syncState.priority = autoPriority  // 0 = user-initiated, 1-3 = auto by On Deck position
        syncState.updatedAt = Date()

        do {
            try context.save()
            logSync.info("📲 Enqueued episode for Watch sync: \(episode.title ?? "Unknown") (file: \(fileURL.lastPathComponent))")
        } catch {
            logSync.error("📲 ❌ Failed to save episode sync state: \(error.localizedDescription)")
            return
        }

        requestTransferPump(reason: "enqueueEpisodeTransfer")
        AppDelegate.scheduleNextWatchSyncPump()
    }

    /// Elevate a user-initiated episode to the front of the transfer queue (priority 0).
    ///
    /// Called when the user explicitly plays an episode. If the episode is already queued,
    /// its priority is bumped so the pump picks it next. If it is not yet queued (e.g. the
    /// auto-sync cap was reached), it is enqueued normally — the priority field ensures it
    /// jumps ahead of any waiting auto-sync entries.
    func prioritizeEpisodeTransfer(
        for episode: Episode,
        context overrideContext: NSManagedObjectContext? = nil
    ) {
        guard FeatureFlags.watchSyncEnabled else { return }

        let context = overrideContext ?? PersistenceController.shared.viewContext

        guard let syncState = episode.getOrCreateWatchSyncState(in: context) else {
            logSync.error("📲 ❌ prioritizeEpisodeTransfer: could not get sync state for \(episode.title ?? "unknown")")
            return
        }

        let currentState = (syncState.state ?? "idle").lowercased()

        // Already transferring — nothing to re-order.
        if ["transferring", "awaitingconfirmation"].contains(currentState) {
            logSync.info("📲 Episode already transferring, skipping prioritize: \(episode.title ?? "")")
            return
        }

        // Already completed on watch — nothing to do.
        if currentState == "completed" && syncState.onWatch {
            return
        }

        let wasQueued = currentState == "queued" && syncState.shouldSync

        syncState.priority = 0  // Highest priority — user-initiated playback
        syncState.shouldSync = true
        syncState.updatedAt = Date()

        if !wasQueued {
            // Not in the queue yet (e.g. auto-sync cap was full). Enqueue it now.
            syncState.state = "queued"
            syncState.progress = 0.0
            logSync.info("📲 Prioritized + enqueued episode for Watch sync: \(episode.title ?? "")")
        } else {
            logSync.info("📲 Elevated episode to priority 0 in Watch sync queue: \(episode.title ?? "")")
        }

        do {
            try context.save()
        } catch {
            logSync.error("📲 ❌ Failed to save prioritized episode sync state: \(error.localizedDescription)")
            return
        }

        requestTransferPump(reason: "prioritizeEpisodeTransfer")
    }

    /// True when a file transfer for this episode is running locally or outstanding in WCSession.
    func hasEpisodeTransferInFlight(_ episodeIdString: String) -> Bool {
        activeTransfers.values.contains { transfer in
            guard let metadata = transfer.file.metadata else { return false }
            return (metadata["episodeId"] as? String) == episodeIdString
        } || (session?.outstandingFileTransfers.contains(where: { transfer in
            guard let metadata = transfer.file.metadata else { return false }
            return (metadata["episodeId"] as? String) == episodeIdString
        }) ?? false)
    }

    /// Whether a replaced file still needs a transfer queued: not when one is running, waiting in
    /// the queue (it starts after hashing the file and then sends the current file), or the
    /// episode is not on / headed for the Watch.
    static func shouldQueueReplacedFileTransfer(state: String?, shouldSync: Bool, onWatch: Bool, transferInFlight: Bool) -> Bool {
        guard shouldSync || onWatch, !transferInFlight else { return false }
        let state = (state ?? "idle").lowercased()
        if ["transferring", "awaitingconfirmation", "removed"].contains(state) { return false }
        if state == "queued" && shouldSync { return false }
        return true
    }

    /// The phone replaced an episode's file (an ad-skip upgrade to the server's copy). If the Watch
    /// holds or is getting the episode, queue the new file so the Watch ends up with the copy its
    /// ad ranges fit. Never called while a transfer of the old file is running.
    func resendReplacedEpisodeFile(_ episode: Episode) {
        guard let syncState = episode.watchSyncState, let id = episode.id,
              Self.shouldQueueReplacedFileTransfer(
                  state: syncState.state, shouldSync: syncState.shouldSync, onWatch: syncState.onWatch,
                  transferInFlight: hasEpisodeTransferInFlight(id.uuidString)) else { return }
        let context = episode.managedObjectContext ?? PersistenceController.shared.viewContext
        syncState.state = "idle"
        syncState.shouldSync = false
        syncState.progress = 0
        syncState.updatedAt = Date()
        do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
        enqueueEpisodeTransfer(for: episode, autoPriority: Self.playlistEpisodeSyncPriority, context: context)
    }

    /// Start transferring an episode file to Apple Watch.
    func startEpisodeTransfer(episode: Episode, syncState: EpisodeWatchSyncState) async -> Bool {
        guard let episodeId = episode.id else {
            logSync.error("📲 ❌ Episode has no id for transfer")
            syncState.state = "error"
            syncState.lastError = "Missing episode ID"
            syncState.updatedAt = Date()
            do { try PersistenceController.shared.viewContext.save() } catch { logSync.error("Core Data save failed: \(error)") }
            return false
        }

        guard let fileURL = resolveEpisodeFileURL(for: episode) else {
            logSync.error("📲 ❌ Episode file not found for \(episodeId)")
            syncState.state = "error"
            syncState.lastError = "Episode file not found"
            syncState.updatedAt = Date()
            do { try PersistenceController.shared.viewContext.save() } catch { logSync.error("Core Data save failed: \(error)") }
            return false
        }

        guard isEpisodeFormatSupportedForWatch(episode, resolvedFileURL: fileURL) else {
            logSync.error("📲 ❌ Episode \(episodeId) has unsupported audio format for watch sync")
            syncState.state = "error"
            syncState.lastError = "Unsupported audio format for Apple Watch"
            syncState.shouldSync = false
            syncState.updatedAt = Date()
            do { try PersistenceController.shared.viewContext.save() } catch { logSync.error("Core Data save failed: \(error)") }
            return false
        }

        // Also catches rows queued before the size limit existed.
        let fileSize = getFileSize(url: fileURL)
        guard !Self.isEpisodeTooLargeForWatch(fileSize: fileSize) else {
            markEpisodeTooLargeForWatch(syncState, episodeId: episodeId, fileSize: fileSize,
                                        context: PersistenceController.shared.viewContext)
            return false
        }

        guard let podcastId = episode.podcast?.id else {
            logSync.error("📲 ❌ Episode \(episodeId) has no podcast ID for transfer metadata")
            syncState.state = "error"
            syncState.lastError = "Missing podcast ID"
            syncState.updatedAt = Date()
            do { try PersistenceController.shared.viewContext.save() } catch { logSync.error("Core Data save failed: \(error)") }
            return false
        }

        guard let session = session else {
            logSync.error("📲 ❌ WCSession not available for episode transfer")
            syncState.state = "error"
            syncState.lastError = "WCSession not available"
            syncState.updatedAt = Date()
            do { try PersistenceController.shared.viewContext.save() } catch { logSync.error("Core Data save failed: \(error)") }
            return false
        }

        guard session.isWatchAppInstalled else {
            logSync.warning("📲 TRANSFER BLOCKED: Watch app not installed for episode \(episodeId)")
            syncState.state = "error"
            syncState.lastError = WatchSyncUserMessage.watchAppNotInstalled
            syncState.lastErrorCode = 7006
            syncState.updatedAt = Date()
            do { try PersistenceController.shared.viewContext.save() } catch { logSync.error("Core Data save failed: \(error)") }
            return false
        }

        let checksum = await ChecksumCache.shared.sha256Hex(of: fileURL)
        let transferUUID = UUID().uuidString
        let artworkData = compactEpisodeArtworkData(for: episode)

        var metadata: [String: Any] = [
            "isEpisode": true,
            "episodeId": episodeId.uuidString,
            "podcastId": podcastId.uuidString,
            "title": episode.title ?? "Episode",
            "podcastTitle": episode.podcast?.title ?? "Podcast",
            "duration": episode.duration,
            "fileSize": fileSize,
            "transferUUID": transferUUID
        ]
        if let artworkData {
            metadata["artworkData"] = artworkData
        }
        // PP-3: ad ranges for episodes whose file is the server's analysed copy (key omitted otherwise).
        metadata.merge(WatchAdRangesSync.transferMetadata(for: episode)) { _, new in new }
        WatchAdRangesSync.noteTransferStarted(episode)
        if let checksum = checksum {
            metadata["checksum"] = checksum
            logSync.info("📲🔐 EPISODE CHECKSUM: SHA256=\(checksum.prefix(16))…")
        }

        // Update sync state to transferring
        syncState.state = "transferring"
        syncState.progress = 0.0
        syncState.lastTransferId = transferUUID
        syncState.updatedAt = Date()
        do { try PersistenceController.shared.viewContext.save() } catch { logSync.error("Core Data save failed: \(error)") }

        let transfer = session.transferFile(fileURL, metadata: metadata)

        // Notify Watch that this episode entered the sync queue
        sendEpisodeTransferQueuedMessage(
            episodeId: episodeId,
            podcastId: podcastId,
            title: episode.title ?? "Episode",
            podcastTitle: episode.podcast?.title ?? "Podcast",
            artworkData: artworkData
        )

        // Store in shared active transfers
        activeTransfers[transferUUID] = transfer

        // Set up progress observation
        setupEpisodeProgressObservation(for: syncState, transferId: transferUUID)

        logSync.info("📲 EPISODE TRANSFER: Started for \(episode.title ?? "Unknown") (\(fileSize) bytes) transferUUID=\(transferUUID)")
        return true
    }

    func compactEpisodeArtworkData(
        for episode: Episode,
        maxDimension: CGFloat = 96,
        maxBytes: Int = 32 * 1024
    ) -> Data? {
        guard
            let sourceData = episode.playableArtwork ?? episode.podcast?.artworkData,
            let image = UIImage(data: sourceData)
        else {
            return nil
        }

        let originalSize = image.size
        guard originalSize.width > 0, originalSize.height > 0 else { return nil }

        let scale = min(maxDimension / max(originalSize.width, originalSize.height), 1.0)
        let targetSize = CGSize(
            width: max(1, floor(originalSize.width * scale)),
            height: max(1, floor(originalSize.height * scale))
        )
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }

        for quality in [0.75, 0.6, 0.5, 0.4, 0.3] {
            if let compressed = resized.jpegData(compressionQuality: quality), compressed.count <= maxBytes {
                return compressed
            }
        }

        guard let fallback = resized.jpegData(compressionQuality: 0.2), fallback.count <= (maxBytes * 2) else {
            return nil
        }
        return fallback
    }

    /// Set up KVO progress observation for an episode transfer.
    func setupEpisodeProgressObservation(for syncState: EpisodeWatchSyncState, transferId: String) {
        guard let transfer = activeTransfers[transferId] else { return }

        let syncStateObjectID = syncState.objectID

        let observer = transfer.progress.observe(\.fractionCompleted, options: [.new, .initial]) { [weak self] progress, change in
            guard let self = self, let newValue = change.newValue else { return }

            let now = Date().timeIntervalSince1970

            Task { @MainActor in
                // Throttle progress updates
                let lastUpdate = self.lastProgressUpdate[transferId] ?? 0
                guard now - lastUpdate >= self.progressUpdateThrottle else { return }
                self.lastProgressUpdate[transferId] = now

                let context = PersistenceController.shared.viewContext
                guard let state = try? context.existingObject(with: syncStateObjectID) as? EpisodeWatchSyncState else { return }
                state.progress = newValue
                state.updatedAt = Date()
                do { try context.save() } catch { self.logSync.error("Core Data save failed: \(error)") }

                // Send progress to Watch with same threshold used for segment progress
                if let episodeId = state.episode?.id {
                    let lastProgress = self.lastReportedProgress[transferId] ?? 0.0
                    if abs(newValue - lastProgress) >= self.progressReportThreshold || newValue >= 1.0 || lastProgress == 0.0 {
                        self.sendEpisodeProgressMessage(episodeId: episodeId, progress: newValue)
                        self.lastReportedProgress[transferId] = newValue
                        if newValue >= 1.0 { self.lastReportedProgress.removeValue(forKey: transferId) }
                    }
                }
            }
        }

        progressObservers[transferId] = observer
    }

    /// Same backoff schedule as the segment lane (see `WatchSyncCoordinator.scheduleSegmentRetry`) —
    /// 30s / 2m / 10m, then give up and surface a terminal error.
    private static let episodeRetryBackoffSeconds: [TimeInterval] = [30, 120, 600]

    /// On a retryable episode transfer failure, stay retryable instead of going terminal:
    /// bump retryCount, stash the error, and schedule an automatic re-queue after the matching
    /// backoff delay. Returns false (caller should fall back to a terminal error) once retries
    /// are exhausted.
    private func scheduleEpisodeRetry(episodeId: UUID, errorMessage: String, errorCode: Int) -> Bool {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
        request.fetchLimit = 1

        guard let episode = try? context.fetch(request).first,
              let syncState = episode.watchSyncState else { return false }

        let attempt = Int(syncState.retryCount)
        guard attempt < Self.episodeRetryBackoffSeconds.count else { return false }

        let delay = Self.episodeRetryBackoffSeconds[attempt]
        syncState.retryCount += 1
        syncState.nextAutoRetryAt = Date().addingTimeInterval(delay)
        syncState.state = "error"
        syncState.lastError = errorMessage
        syncState.lastErrorCode = Int32(errorCode)
        syncState.updatedAt = Date()
        do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }

        logSync.warning("🔁 EPISODE RETRY: scheduling retry \(syncState.retryCount)/\(Self.episodeRetryBackoffSeconds.count) for episode \(episodeId) in \(Int(delay))s")

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let context = PersistenceController.shared.viewContext
            let request = NSFetchRequest<Episode>(entityName: "Episode")
            request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
            request.fetchLimit = 1
            guard let episode = try? context.fetch(request).first,
                  let syncState = episode.watchSyncState,
                  syncState.state?.lowercased() == "error",
                  syncState.shouldSync else { return }

            syncState.state = "queued"
            syncState.updatedAt = Date()
            do { try context.save() } catch { self.logSync.error("Core Data save failed: \(error)") }
            self.requestTransferPump(reason: "episodeAutoRetry")
        }

        return true
    }

    /// Reset retry bookkeeping after a success so a later unrelated failure starts fresh.
    private func resetEpisodeRetryState(_ syncState: EpisodeWatchSyncState) {
        syncState.retryCount = 0
        syncState.nextAutoRetryAt = nil
    }

    /// Handle the completion of an episode file transfer.
    func handleEpisodeTransferCompletion(error: Error?, episodeId: UUID) {
        // Check for specific WatchConnectivity errors
        if let nsError = error as? NSError {
            if nsError.domain == "com.apple.watchconnectivity" && nsError.code == 7013 {
                let errorMsg = WatchSyncUserMessage.fileAccessDenied
                logSync.error("📲❌ EPISODE FILE ACCESS DENIED (7013): \(errorMsg)")
                updateEpisodeSyncStateById(episodeId, state: "error", error: errorMsg, errorCode: 7013)
                return
            }
            if nsError.domain == "com.apple.watchconnectivity" && nsError.code == 7006 {
                let errorMsg = WatchSyncUserMessage.watchAppNotInstalled
                logSync.warning("📲⚠️ EPISODE WATCH APP NOT INSTALLED (7006): marking episode \(episodeId) blocked")
                updateEpisodeSyncStateById(episodeId, state: "error", error: errorMsg, errorCode: 7006)
                return
            }
        }

        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
        request.fetchLimit = 1

        do {
            guard let episode = try context.fetch(request).first else {
                logSync.error("📲 ❌ Could not find episode \(episodeId) for transfer completion")
                return
            }

            if let error = error {
                let nsError = error as NSError
                let syncError = SyncError.from(nsError: nsError, episodeId: episodeId)
                logSync.error("📲 ❌ Episode transfer failed for \(episode.title ?? "Unknown"): \(error.localizedDescription) [category=\(syncError.category) retryable=\(syncError.isRetryable)]")

                if syncError.isRetryable {
                    recordEpisodeFailureForCircuitBreaker(error: error.localizedDescription)
                }

                let retryScheduled = syncError.isRetryable && scheduleEpisodeRetry(
                    episodeId: episodeId,
                    errorMessage: syncError.userMessage,
                    errorCode: syncError.errorCode
                )
                if !retryScheduled, let syncState = episode.watchSyncState {
                    syncState.state = "error"
                    syncState.lastError = syncError.userMessage
                    syncState.lastErrorCode = Int32(syncError.errorCode)
                    // Terminal error: clear the pending-retry marker so sweepExpiredRetryStates
                    // does not re-queue this exhausted item forever (the last scheduleEpisodeRetry
                    // left a now-past nextAutoRetryAt). retryCount is preserved for diagnostics. (R1)
                    syncState.nextAutoRetryAt = nil
                    syncState.updatedAt = Date()
                }
            } else {
                logSync.info("📲 ✅ Episode transfer sent for \(episode.title ?? "Unknown"); awaiting watch confirmation")
                if let syncState = episode.watchSyncState {
                    resetEpisodeRetryState(syncState)
                    syncState.state = "awaitingConfirmation"
                    syncState.progress = 1.0
                    syncState.updatedAt = Date()
                }
            }

            do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }

        } catch {
            logSync.error("📲 ❌ Failed to fetch episode for transfer completion: \(error.localizedDescription)")
        }
    }

    /// Stops syncing an episode whose file is over `maxWatchEpisodeBytes`; the error chip on
    /// iPhone explains why, with no retry (retrying can't make the file fit).
    func markEpisodeTooLargeForWatch(
        _ syncState: EpisodeWatchSyncState,
        episodeId: UUID,
        fileSize: Int64,
        context: NSManagedObjectContext
    ) {
        // Enqueue runs often for the same episode; only the first time changes and logs anything.
        guard syncState.lastErrorCode != Int32(Self.episodeTooLargeErrorCode) || syncState.shouldSync
                || (syncState.state ?? "").lowercased() != "error" else { return }
        logSync.warning("📲 ⚠️ Episode \(episodeId) is \(fileSize / 1_000_000) MB, over the Watch limit; not syncing")
        syncState.state = "error"
        syncState.shouldSync = false
        syncState.lastError = WatchSyncUserMessage.episodeTooLarge
        syncState.lastErrorCode = Int32(Self.episodeTooLargeErrorCode)
        syncState.updatedAt = Date()
        do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
    }

    /// Update an episode's sync state by episode ID (used when episode object is not available).
    func updateEpisodeSyncStateById(_ episodeId: UUID, state: String, error: String? = nil, errorCode: Int32 = 0) {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
        request.fetchLimit = 1

        do {
            if let episode = try context.fetch(request).first,
               let syncState = episode.watchSyncState {
                syncState.state = state
                syncState.lastError = error
                syncState.lastErrorCode = errorCode
                if ["error", "idle", "removed"].contains(state.lowercased()) {
                    syncState.lastTransferId = nil
                }
                syncState.updatedAt = Date()
                try context.save()
            }
        } catch {
            logSync.error("📲 ❌ Failed to update episode sync state by id: \(error.localizedDescription)")
        }
    }

    /// Called when watch confirms successful episode file receipt.
    func handleWatchEpisodeConfirmation(episodeId: UUID, fileSize: Int64, availableStorageBytes: Int64? = nil, totalStorageBytes: Int64? = nil) {
        updateWatchAvailableStorageSnapshot(availableStorageBytes, totalStorageBytes)
        logSync.info("📲 ✅ WATCH CONFIRMED: Episode \(episodeId) received (\(fileSize) bytes)")

        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
        request.fetchLimit = 1

        do {
            guard let episode = try context.fetch(request).first else {
                logSync.error("📲 ❌ Could not find episode \(episodeId) for confirmation")
                return
            }

            if let syncState = episode.watchSyncState {
                // Idempotency guard: skip duplicate confirmations from dual-delivery
                // (Watch sends via both transferUserInfo and sendMessage)
                if syncState.state == "completed" {
                    logSync.info("📲 ⏭️ Episode \(episode.title ?? "Unknown") already confirmed — skipping duplicate")
                    return
                }

                resetEpisodeRetryState(syncState)
                let phoneFileSize = resolveEpisodeFileURL(for: episode).map { getFileSize(url: $0) }
                WatchAdRangesSync.noteWatchConfirmed(
                    episodeID: episodeId, reportedSize: fileSize, phoneFileSize: phoneFileSize)
                syncState.state = "completed"
                syncState.onWatch = true
                syncState.progress = 1.0
                syncState.updatedAt = Date()
            }

            try context.save()
            resetEpisodeFailureCircuitBreaker(reason: "watchConfirmation")
            logSync.info("📲 ✅ Episode \(episode.title ?? "Unknown") marked as completed on Watch")
        } catch {
            logSync.error("📲 ❌ Failed to process episode confirmation: \(error.localizedDescription)")
        }
        requestTransferPump(reason: "watchEpisodeConfirmation")
    }

    /// Called when watch reports episode receive error.
    func handleWatchEpisodeError(
        episodeId: UUID,
        error: String,
        failureReason: String? = nil,
        errorCode: Int? = nil,
        availableStorageBytes: Int64? = nil,
        totalStorageBytes: Int64? = nil
    ) {
        updateWatchAvailableStorageSnapshot(availableStorageBytes, totalStorageBytes)

        let syncError = SyncError.fromMessage(
            error,
            code: errorCode ?? -1,
            episodeId: episodeId
        )
        logSync.error("📲 ❌ WATCH EPISODE ERROR: Episode \(episodeId) receive failed: \(error) [category=\(syncError.category) code=\(syncError.errorCode) retryable=\(syncError.isRetryable)]")

        if syncError.isRetryable {
            recordEpisodeFailureForCircuitBreaker(error: error)
        }

        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
        request.fetchLimit = 1

        do {
            if let episode = try context.fetch(request).first,
               let syncState = episode.watchSyncState {
                syncState.state = "error"
                syncState.lastError = error
                syncState.lastErrorCode = Int32(syncError.errorCode)
                syncState.shouldSync = syncError.category != .diskSpace
                syncState.updatedAt = Date()
                try context.save()

                if syncError.category == .diskSpace {
                    logSync.error("📲 ❌ EPISODE SYNC BLOCKED: Insufficient Watch storage for episode \(episodeId)")
                    requestTransferPump(reason: "episodeDiskSpaceError")
                    return
                }
            }
        } catch {
            logSync.error("📲 ❌ Failed to update episode error state: \(error.localizedDescription)")
        }
        requestTransferPump(reason: "watchEpisodeError")
    }

    /// The Watch's local storage cleanup evicted a synced episode file. Not a transfer failure —
    /// the file arrived and was later deleted for space — so re-queue directly instead of going
    /// through the error/retry-with-backoff path.
    func handleWatchEpisodeEvicted(episodeId: UUID) {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
        request.fetchLimit = 1

        guard let episode = (try? context.fetch(request))?.first,
              let syncState = episode.watchSyncState,
              syncState.shouldSync else {
            logSync.warning("🧹 EPISODE EVICTED: episode \(episodeId) not found or not sync-marked, ignoring")
            return
        }

        logSync.warning("🧹 EPISODE EVICTED: \(episode.title ?? episodeId.uuidString) removed by watch storage cleanup — re-queuing")
        syncState.state = "queued"
        syncState.onWatch = false
        syncState.lastError = nil
        syncState.lastErrorCode = 0
        syncState.updatedAt = Date()
        do {
            try context.save()
        } catch {
            logSync.error("📲 ❌ Failed to save episode eviction re-queue: \(error.localizedDescription)")
        }
        requestTransferPump(reason: "watchEpisodeEvicted")
    }

    /// Remove an episode from the Watch: cancels any in-flight transfer, resets sync state,
    /// and pushes a delete command to the Watch so it removes the local file.
    /// Called when the user archives an episode from the iPhone On Deck list.
    func removeEpisodeFromWatch(_ episode: Episode) {
        guard let episodeId = episode.id else { return }

        cancelEpisodeTransfer(for: episode)

        // Mark as explicitly user-removed so the pump won't re-queue it
        let context = PersistenceController.shared.viewContext
        if let syncState = episode.watchSyncState {
            syncState.state = "removed"
            syncState.onWatch = false
            syncState.updatedAt = Date()
            do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
        }

        // Push delete command to Watch via guaranteed-delivery transferUserInfo
        let message: [String: Any] = [
            "action": "deleteEpisodeFromWatch",
            "episodeId": episodeId.uuidString,
            "timestamp": Date().timeIntervalSince1970
        ]
        session?.transferUserInfo(message)
        logSync.info("📲 EPISODE REMOVE: Sent deleteEpisodeFromWatch to Watch for \(episode.title ?? episodeId.uuidString)")
    }

    /// Cancel an in-progress or queued episode transfer.
    func cancelEpisodeTransfer(for episode: Episode) {
        guard let episodeId = episode.id else { return }
        let episodeIdString = episodeId.uuidString

        cancelEpisodeTransfers(matching: episodeIdString)

        // Reset sync state
        let context = PersistenceController.shared.viewContext
        if let syncState = episode.watchSyncState {
            syncState.state = "idle"
            syncState.shouldSync = false
            syncState.progress = 0.0
            syncState.updatedAt = Date()
            do { try context.save() } catch { logSync.error("Core Data save failed: \(error)") }
        }

        logSync.info("📲 Episode transfer cancelled: \(episode.title ?? "Unknown")")
        requestTransferPump(reason: "cancelEpisodeTransfer")
    }

    func resetEpisodeSyncState(for episodeId: UUID) {
        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
        request.fetchLimit = 1

        guard let episode = try? context.fetch(request).first,
              let syncState = episode.watchSyncState else {
            logSync.warning("📲 RESET EPISODE SYNC: Episode \(episodeId) not found")
            return
        }

        let currentState = (syncState.state ?? "idle").lowercased()
        guard currentState == "removed" else {
            logSync.info("📲 RESET EPISODE SYNC: Episode \(episodeId) is not in 'removed' state (current: \(currentState)), skipping")
            return
        }

        syncState.state = "idle"
        syncState.shouldSync = true
        syncState.lastError = nil
        syncState.lastErrorCode = 0
        syncState.progress = 0.0
        syncState.updatedAt = Date()

        do {
            try context.save()
            logSync.info("📲 RESET EPISODE SYNC: Episode \(episode.title ?? episodeId.uuidString) reset to idle, sync re-enabled")
            requestTransferPump(reason: "userReenabledSync")
        } catch {
            logSync.error("📲 RESET EPISODE SYNC: Failed to save for \(episodeId): \(error.localizedDescription)")
        }
    }

    func handleWatchEpisodeRemoval(
        episodeId: UUID,
        requestedAt: Date,
        context overrideContext: NSManagedObjectContext? = nil
    ) {
        let context = overrideContext ?? PersistenceController.shared.viewContext
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "id == %@", episodeId as CVarArg)
        request.fetchLimit = 1

        do {
            guard let episode = try context.fetch(request).first else {
                logSync.warning("📲 WATCH REMOVE: Episode \(episodeId) not found")
                return
            }

            let syncState = episode.getOrCreateWatchSyncState(in: context)
            if let updatedAt = syncState?.updatedAt, updatedAt > requestedAt {
                logSync.info("📲 WATCH REMOVE: Ignoring stale removal for episode \(episodeId)")
                return
            }

            cancelEpisodeTransfers(matching: episodeId.uuidString)

            if let syncState {
                syncState.shouldSync = false
                syncState.onWatch = false
                syncState.state = "removed"
                syncState.progress = 0.0
                syncState.lastError = nil
                syncState.lastErrorCode = 0
                syncState.lastTransferId = nil
                syncState.updatedAt = Date()
            }

            if context.hasChanges {
                try context.save()
            }

            logSync.info("📲 WATCH REMOVE: Episode \(episode.title ?? "Unknown") removed from Watch and archived from On Deck")
            requestTransferPump(reason: "watchEpisodeRemoval")
        } catch {
            logSync.error("📲 ❌ WATCH REMOVE: Failed to process episode removal \(episodeId): \(error.localizedDescription)")
        }
    }

    func cancelEpisodeTransfers(matching episodeIdString: String) {
        for (transferId, transfer) in activeTransfers {
            if let meta = transfer.file.metadata,
               meta["isEpisode"] as? Bool == true,
               meta["episodeId"] as? String == episodeIdString {
                transfer.cancel()
                cleanupTransfer(transferId: transferId)
            }
        }

        cancelOutstandingFileTransfers { metadata in
            guard let transferEpisodeId = metadata["episodeId"] as? String else { return false }
            return transferEpisodeId == episodeIdString
        }
    }

    /// Re-queue any episodes that should be synced but aren't actively transferring.
    func ensurePreferredEpisodeSyncsAreQueued(context overrideContext: NSManagedObjectContext? = nil) async {
        guard canEnqueueTransfer(lane: .episode) else {
            logSync.warning("📱 💾 EPISODE SYNC: Deferring ensurePreferredEpisodeSyncs due to watch free-space backpressure")
            return
        }
        let podcastWatchSyncEnabled = UserDefaults.standard.bool(forKey: AppPreferenceKey.syncSubscribedPodcastsToWatch)
        let context = overrideContext ?? PersistenceController.shared.viewContext
        let request = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        request.predicate = NSPredicate(format: "shouldSync == YES")

        do {
            if podcastWatchSyncEnabled {
                let visibleContinueListeningEpisodes = try HomeFeedPolicy.visiblePodcastContinueListeningEpisodes(in: context)
                for episode in visibleContinueListeningEpisodes {
                    // `visiblePodcastContinueListeningEpisodes` is the shared Home-feed
                    // query and deliberately does not filter archived episodes — the
                    // iPhone's own Continue Listening row still shows them. The Watch
                    // payload does filter them (buildContinueListeningPayload), so the
                    // archive check belongs here, at the Watch-sync consumer, to keep the
                    // queue in agreement with the authoritative library.
                    guard let podcast = episode.podcast,
                          podcast.subscribed != nil,
                          !episode.isArchivedFromOnDeck,
                          episode.localFileURL != nil else {
                        continue
                    }

                    let currentState = episode.watchSyncState?.state?.lowercased() ?? "idle"
                    let shouldSync = episode.watchSyncState?.shouldSync ?? false

                    // Staleness guard: completed states older than 1 hour may not reflect
                    // watch reality. Let them fall through so inventory reconciliation
                    // can verify and reset if needed.
                    var treatAsActive = shouldSync && ["queued", "transferring", "awaitingconfirmation"].contains(currentState)
                    if currentState == "completed", shouldSync {
                        let updatedAt = episode.watchSyncState?.updatedAt ?? .distantPast
                        let staleness = Date().timeIntervalSince(updatedAt)
                        if staleness < 3600 {
                            treatAsActive = true
                        }
                    }
                    if treatAsActive || currentState == "removed" {
                        continue
                    }

                    enqueueEpisodeTransfer(for: episode, context: context)
                }
            } else {
                logSync.info("📱 EPISODE SYNC: Skipping Continue Listening queue — podcast sync disabled")
            }

            // Synced-playlist episodes (manual + smart). Unlike the Continue
            // Listening branch above, membership in a syncToWatch playlist is the
            // user's explicit intent to sync, so there is deliberately NO
            // subscription guard here — an episode added to a synced playlist
            // syncs regardless of whether its show is subscribed. This is the
            // self-healing hook: because this sweep runs on startup, foreground
            // resume, and watch reconnect, existing synced playlists reconcile
            // without the user re-toggling anything.
            // Synced-playlist episodes that are NOT yet downloaded are handled by the
            // capped readiness downloader (PodcastDownloadManager.reconcileProtected-
            // ReadinessDownloads, driven by Playlist.watchSyncEpisodes(limit:)). We
            // deliberately do NOT kick an uncapped phone download from this sweep —
            // doing so would pull episodes past the user's per-playlist cap that the
            // authoritative library list then prunes, causing prune/re-send churn. So
            // both loops below simply skip undownloaded episodes; the readiness layer
            // pulls the capped set, and the download-completion hook re-enqueues them.
            let manualPlaylistEpisodes = (try? Self.syncedManualPlaylistEpisodes(in: context)) ?? []
            for episode in manualPlaylistEpisodes {
                // Playlist membership is an explicit user request, so — unlike the
                // Continue Listening path above — do not gate on podcast subscription.
                // This keeps the safety net consistent with isEpisodeEligibleForWatchSync
                // and recomputePlaylistSyncEligibility, which never require a subscription.
                guard episode.localFileURL != nil else {
                    continue
                }

                let currentState = episode.watchSyncState?.state?.lowercased() ?? "idle"
                let shouldSync = episode.watchSyncState?.shouldSync ?? false

                var treatAsActive = shouldSync && ["queued", "transferring", "awaitingconfirmation"].contains(currentState)
                if currentState == "completed", shouldSync {
                    let updatedAt = episode.watchSyncState?.updatedAt ?? .distantPast
                    let staleness = Date().timeIntervalSince(updatedAt)
                    if staleness < 3600 {
                        treatAsActive = true
                    }
                }
                if treatAsActive || currentState == "removed" {
                    continue
                }

                enqueueEpisodeTransfer(for: episode, autoPriority: Self.playlistEpisodeSyncPriority, context: context)
            }

            let smartPlaylistEpisodes = (try? Self.syncedSmartPlaylistEpisodes(in: context)) ?? []
            let smartEpisodeIDs = Set(smartPlaylistEpisodes.map(\.objectID))
            for episode in smartPlaylistEpisodes {
                // Explicit playlist opt-in — do not gate on podcast subscription (see
                // the manual-playlist loop above).
                guard episode.localFileURL != nil else {
                    continue
                }

                let currentState = episode.watchSyncState?.state?.lowercased() ?? "idle"
                let shouldSync = episode.watchSyncState?.shouldSync ?? false

                // Staleness guard: completed states older than 1 hour may not reflect
                // watch reality. Let them fall through so inventory reconciliation
                // can verify and reset if needed.
                var treatAsActive = shouldSync && ["queued", "transferring", "awaitingconfirmation"].contains(currentState)
                if currentState == "completed", shouldSync {
                    let updatedAt = episode.watchSyncState?.updatedAt ?? .distantPast
                    let staleness = Date().timeIntervalSince(updatedAt)
                    if staleness < 3600 {
                        treatAsActive = true
                    }
                }
                if treatAsActive || currentState == "removed" {
                    continue
                }

                enqueueEpisodeTransfer(for: episode, autoPriority: Self.playlistEpisodeSyncPriority, context: context, smartEpisodeIDs: smartEpisodeIDs)
            }

            let states = try context.fetch(request)
            var updatedCount = 0
            var clearedUnavailableCount = 0
            var clearedIneligibleCount = 0
            let activeStates = ["completed", "transferring", "queued", "awaitingconfirmation", "removed"]

            for syncState in states {
                guard let episode = syncState.episode else {
                    context.delete(syncState)
                    updatedCount += 1
                    continue
                }

                if episode.localFileURL == nil || resolveEpisodeFileURL(for: episode) == nil {
                    if EpisodeWatchSyncPolicy.handleLocalFileUnavailable(
                        for: episode,
                        clearLocalFileURL: true
                    ) {
                        updatedCount += 1
                        clearedUnavailableCount += 1
                    }
                    continue
                }

                // ── Check On Deck / Continue Listening eligibility ──
                guard Self.isEpisodeEligibleForWatchSync(episode, in: context, smartEpisodeIDs: smartEpisodeIDs) else {
                    syncState.shouldSync = false
                    syncState.updatedAt = Date()
                    updatedCount += 1
                    clearedIneligibleCount += 1
                    logSync.info("📲 Cleared watch sync intent for episode no longer in On Deck or Continue Listening: \(episode.title ?? "")")
                    continue
                }

                let currentState = syncState.state?.lowercased() ?? "idle"
                if !activeStates.contains(currentState) {
                    syncState.state = "queued"
                    syncState.progress = 0.0
                    syncState.updatedAt = Date()
                    updatedCount += 1
                }
            }

            if updatedCount > 0 {
                try context.save()
                let requeuedCount = updatedCount - clearedUnavailableCount - clearedIneligibleCount
                if requeuedCount > 0 {
                    logSync.info("📲 Re-queued \(requeuedCount) episode(s) for Watch sync")
                }
                if clearedUnavailableCount > 0 {
                    logSync.info("📲 Cleared Watch sync intent for \(clearedUnavailableCount) episode(s) missing a local file")
                }
                if clearedIneligibleCount > 0 {
                    logSync.info("📲 Cleared Watch sync intent for \(clearedIneligibleCount) episode(s) no longer in On Deck or Continue Listening")
                    WatchConnectivityManager.shared.sendAuthoritativeLibraryList()
                }
            }

            requestTransferPump(reason: "ensurePreferredEpisodeSyncs")
            AppDelegate.scheduleNextWatchSyncPump()
        } catch {
            logSync.error("📲 ❌ Failed to ensure preferred episode syncs: \(error.localizedDescription)")
        }
    }

}

extension Playlist {
    /// Episodes from this playlist that should be kept ready on the Watch, honoring
    /// the user's per-playlist episode cap (`WatchPlaylistSyncLimit`). This is the
    /// single source of truth shared by the readiness downloader, the transfer queue,
    /// and the authoritative library list so all three agree on the same set.
    ///
    /// The user cap applies only to user-created playlists. System playlists (On Deck)
    /// have their own established sync path, so they are treated as "all unplayed" here
    /// and keep whatever bound their smart definition already imposes.
    func watchSyncEpisodes(limit: WatchPlaylistSyncLimit, caller: PlaylistResolutionCaller = .watchEligibility) -> [Episode] {
        let effectiveLimit: WatchPlaylistSyncLimit = (systemKey != nil) ? .allUnplayed : limit
        let episodes = expandedWatchPlaylistEpisodes(
            maxSmartLimit: effectiveLimit.maxEpisodes,
            includeCompleted: effectiveLimit.includesPlayed, caller: caller
        )
        if let cap = effectiveLimit.maxEpisodes {
            return Array(episodes.prefix(cap))
        }
        return episodes
    }

    func expandedWatchPlaylistEpisodes(maxSmartLimit: Int? = nil, includeCompleted: Bool = true, caller: PlaylistResolutionCaller = .watchEligibility) -> [Episode] {
        if isSmartPlaylist {
            // `resolvedSmartEpisodes` already drops archived episodes.
            let episodes = resolvedSmartEpisodes(maxLimit: maxSmartLimit, caller: caller)
                .filter(\.isPlayable)
            return includeCompleted ? episodes : episodes.filter { !$0.isPlayed }
        }

        return orderedItems.flatMap {
            $0.expandedWatchPlaylistEpisodes(includeCompleted: includeCompleted)
        }
    }
}

extension PlaylistItem {
    // Archived episodes are filtered out here so a Watch "Remove" swipe dismisses an
    // episode from manual playlists too, matching the smart-playlist path.
    func expandedWatchPlaylistEpisodes(includeCompleted: Bool = true) -> [Episode] {
        switch resolvedKind {
        case .episode:
            guard let episode, episode.isPlayable, !episode.isArchivedFromOnDeck else { return [] }
            return includeCompleted || !episode.isPlayed ? [episode] : []
        case .podcast:
            guard let podcast else { return [] }
            let episodes = PodcastEpisodeOrdering.watchSyncOrderedEpisodes(for: podcast)
                .filter { $0.isPlayable && !$0.isArchivedFromOnDeck }
            return includeCompleted ? episodes : episodes.filter { !$0.isPlayed }
        case .invalid:
            return []
        }
    }
}
