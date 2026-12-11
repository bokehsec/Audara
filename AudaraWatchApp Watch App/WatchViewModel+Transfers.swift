import SwiftUI
import WatchConnectivity
import Combine
import Foundation
import CryptoKit
import WatchKit

extension WatchViewModel {
    func handleTransferQueued(_ message: [String: Any]) {
        guard let audiobookIdString = message["audiobookId"] as? String,
              let audiobookId = UUID(uuidString: audiobookIdString) else {
            Log.info("⌚ transferQueued: missing or invalid audiobookId")
            return
        }
        
        Log.info("⌚ Transfer queued for audiobook: \(audiobookId)")
        if let title = message["title"] as? String {
            let cleanedTitle = sanitizeTitle(title).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanedTitle.isEmpty {
                syncTitleByBook[audiobookId] = cleanedTitle
            }
        }
        clearTransferRetryState(for: audiobookId)
        syncingBookIds.insert(audiobookId)
        transferProgressByBook[audiobookId] = 0.0
        
        // Update general sync state
        isSyncing = !syncingBookIds.isEmpty
        updateSyncStatusMessage()
        pruneSegmentManifestCache()
    }
    
    func handleTransferProgress(_ message: [String: Any]) {
        guard let audiobookIdString = message["audiobookId"] as? String,
              let audiobookId = UUID(uuidString: audiobookIdString),
              let progress = message["progress"] as? Double else {
            Log.info("⌚ transferProgress: missing required fields")
            return
        }
        
        let displayProgress = doubleValue(from: message["bookProgress"]) ?? progress
        let clampedProgress = max(0.0, min(1.0, displayProgress))
        Log.info("⌚ Transfer progress for \(audiobookId): \(String(format: "%.1f%%", clampedProgress * 100))")
        
        clearTransferRetryState(for: audiobookId)
        transferProgressByBook[audiobookId] = clampedProgress
        syncingBookIds.insert(audiobookId)
        
        // Update general sync state
        isSyncing = !syncingBookIds.isEmpty
        updateSyncStatusMessage()
        
        // Notify UI to refresh sync status
        NotificationCenter.default.post(name: .watchSyncStatusChanged, object: nil)
    }
    
    func handleTransferFinished(_ message: [String: Any]) {
        guard let audiobookIdString = message["audiobookId"] as? String,
              let audiobookId = UUID(uuidString: audiobookIdString) else {
            // Fallback: clear all syncing if no specific audiobook ID
            Log.info("⌚ Transfer finished (clearing all)")
            syncingBookIds.removeAll()
            transferProgressByBook.removeAll()
            syncTitleByBook.removeAll()
            transferRetryCountByBook.removeAll()
            transferRetryWorkItems.values.forEach { $0.cancel() }
            transferRetryWorkItems.removeAll()
            isSyncing = false
            pruneSegmentManifestCache()
            return
        }
        
        Log.info("⌚ Transfer finished for audiobook: \(audiobookId)")
        audioManager.markAudiobookFilePresent(audiobookId)
        clearTransferRetryState(for: audiobookId)
        syncingBookIds.remove(audiobookId)
        transferProgressByBook.removeValue(forKey: audiobookId)
        syncTitleByBook.removeValue(forKey: audiobookId)
        
        // Update general sync state
        isSyncing = !syncingBookIds.isEmpty
        
        if syncingBookIds.isEmpty {
            // all done
        } else {
            updateSyncStatusMessage()
        }
        
        // Notify UI to refresh local library view
        NotificationCenter.default.post(name: .watchSyncStatusChanged, object: nil)
        pruneSegmentManifestCache()
    }
    
    func handleTransferError(_ message: [String: Any]) {
        guard let audiobookIdString = message["audiobookId"] as? String,
              let audiobookId = UUID(uuidString: audiobookIdString) else {
            Log.info("⌚ Transfer error: missing audiobookId")
            return
        }
        
        let errorMsg = message["error"] as? String ?? "Transfer failed"
        let failureReason = message["failureReason"] as? String
        Log.info("⌚ Transfer error for \(audiobookId): \(errorMsg)")
        
        syncingBookIds.remove(audiobookId)
        transferProgressByBook.removeValue(forKey: audiobookId)
        // syncTitleByBook cleared only on terminal failure — preserve through retries

        // Update general sync state
        isSyncing = !syncingBookIds.isEmpty

        // The iPhone now owns retry scheduling (see WatchSyncCoordinator.scheduleSegmentRetry) —
        // the watch no longer re-requests transfers itself. This just reflects the failure in
        // local UI state; the phone will re-send automatically if the error was retryable.
        clearTransferRetryState(for: audiobookId)
        syncTitleByBook.removeValue(forKey: audiobookId)
        if isAudiobookStorageFailure(reason: failureReason, error: errorMsg) {
            infoMessage = WatchIngestFailureReason.insufficientStorageMessage
        } else {
            infoMessage = "Sync failed: \(errorMsg)"
            scheduleInfoClear()
        }
        
        if !syncingBookIds.isEmpty {
            updateSyncStatusMessage()
        }
        
        // Notify UI to refresh sync status
        NotificationCenter.default.post(name: .watchSyncStatusChanged, object: nil)
        pruneSegmentManifestCache()
    }

    func handleEpisodeTransferQueued(_ message: [String: Any]) {
        guard let idString = message["episodeId"] as? String,
              let episodeId = UUID(uuidString: idString) else {
            Log.info("⌚ episodeTransferQueued: missing or invalid episodeId")
            return
        }
        // Pre-cache title so the queue view can display it immediately
        if let title = message["title"] as? String,
           let podcastTitle = message["podcastTitle"] as? String,
           let podcastIdString = message["podcastId"] as? String {
            let key = "local_episode_meta_\(episodeId.uuidString)"
            var meta = UserDefaults.standard.dictionary(forKey: key) ?? [:]
            meta["title"] = title
            meta["podcastTitle"] = podcastTitle
            meta["podcastId"] = podcastIdString
            meta["duration"] = 0.0
            if let artworkData = Self.episodeArtworkData(from: message) {
                saveEpisodeArtworkData(artworkData, for: episodeId)
            }
            UserDefaults.standard.set(meta, forKey: key)
        }
        Log.info("⌚ Episode transfer queued: \(episodeId)")
        syncingEpisodeIds.insert(episodeId)
        transferProgressByEpisode[episodeId] = 0.0
        isSyncing = true
        updateSyncStatusMessage()
    }

    func handleEpisodeTransferProgress(_ message: [String: Any]) {
        guard let idString = message["episodeId"] as? String,
              let episodeId = UUID(uuidString: idString),
              let progress = message["progress"] as? Double else {
            Log.info("⌚ episodeTransferProgress: missing required fields")
            return
        }
        let clamped = max(0.0, min(1.0, progress))
        Log.info("⌚ Episode transfer progress \(episodeId): \(String(format: "%.1f%%", clamped * 100))")
        syncingEpisodeIds.insert(episodeId)
        transferProgressByEpisode[episodeId] = clamped
        isSyncing = true
        updateSyncStatusMessage()
    }

    func clearTransferRetryState(for audiobookId: UUID) {
        transferRetryWorkItems[audiobookId]?.cancel()
        transferRetryWorkItems.removeValue(forKey: audiobookId)
        transferRetryCountByBook.removeValue(forKey: audiobookId)
    }
    
    func updateSyncStatusMessage() {
    }
    
    // MARK: - WCSessionDelegate
    
    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Log.connectivity("🎯 DELEGATE CALLED: session(_:activationDidCompleteWith:error:)")
        if let error = error {
            Log.error("⌚❌ SESSION ACTIVATION FAILED: \(error.localizedDescription)")
            Log.error("⌚❌ ERROR DETAILS: domain=\((error as NSError).domain) code=\((error as NSError).code)")
            DispatchQueue.main.async {
                self.connectionRetryCount = 0
            }
        } else {
            Log.connectivity("⌚✅ SESSION ACTIVATION SUCCESS: state=\(activationState.rawValue)")
            Log.connectivity("📊 WATCH SESSION DETAILS:")
            Log.connectivity("   🌐 activationState: \(activationState.rawValue) (\(activationState == .activated ? "ACTIVE" : "INACTIVE"))")
            Log.connectivity("   🔗 isReachable: \(session.isReachable)")
            Log.connectivity("   🔗 isCompanionAppInstalled: \(session.isCompanionAppInstalled)")
            Log.connectivity("   🎯 delegate: \(String(describing: session.delegate))")
            Log.connectivity("   ✅ delegate is WatchViewModel: \(session.delegate is WatchViewModel)")
            Log.connectivity("   📱 outstandingFileTransfers: \(session.outstandingFileTransfers.count)")
            Log.connectivity("   📱 hasContentPending: \(session.hasContentPending)")
            
            // Log any outstanding transfers for debugging
            if session.outstandingFileTransfers.count > 0 {
                Log.sync("📋 OUTSTANDING TRANSFERS AT ACTIVATION:")
                for (index, transfer) in session.outstandingFileTransfers.enumerated() {
                    let metadata = transfer.file.metadata ?? [:]
                    let audiobookId = metadata["audiobookId"] as? String ?? "unknown"
                    let progress = transfer.progress.fractionCompleted
                    Log.sync("   \(index + 1). \(transfer.file.fileURL.lastPathComponent) - \(audiobookId) (\(String(format: "%.1f%%", progress * 100)))")
                }
            }
            
            DispatchQueue.main.async {
                self.completeSessionSetup()
                // Ops queued before the session existed can go to the durable queue now.
                self.flushPendingOps()
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        Log.info("🎯🎯🎯 DELEGATE CALLED: session(_:didReceive file:) - FILE TRANSFER RECEIVED!")
        Log.info("📋 SESSION INFO: delegate=\(String(describing: session.delegate)), isReachable=\(session.isReachable)")

        // Perform heavy I/O off the main actor using the background ingestor
        let resultOrError: Result<WatchIngestResult, Error>
        do {
            let result = try WatchFileIngestor.shared.ingest(file: file)
            resultOrError = .success(result)
        } catch {
            resultOrError = .failure(error)
        }

        // Route minimal UI/state updates back to the main actor
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            switch resultOrError {
            case .failure(let err):
                Log.error("❌ FILE SAVE FAILED: \(err.localizedDescription)")
                // Try to extract IDs from metadata for error report
                if let isEpisode = file.metadata?["isEpisode"] as? Bool, isEpisode {
                    if let idString = file.metadata?["episodeId"] as? String, let uuid = UUID(uuidString: idString) {
                        let nsError = err as NSError
                        let storageInfo = WatchStorageManager.shared.getActualDeviceStorageInfo()
                        self.sendEpisodeReceiveError(
                            episodeId: uuid,
                            error: err.localizedDescription,
                            failureReason: nsError.userInfo["failureReason"] as? String,
                            errorCode: nsError.code,
                            availableStorageBytes: storageInfo.available,
                            totalStorageBytes: storageInfo.total
                        )
                    }
                } else if let idString = file.metadata?["audiobookId"] as? String, let uuid = UUID(uuidString: idString) {
                    let nsError = err as NSError
                    let failureReason = nsError.userInfo["failureReason"] as? String
                    let storageInfo = WatchStorageManager.shared.getActualDeviceStorageInfo()

                    let segmentIndexAny = file.metadata?["segmentIndex"]
                    let segmentIndex: Int? = {
                        if let n = segmentIndexAny as? NSNumber { return n.intValue }
                        if let i = segmentIndexAny as? Int { return i }
                        if let i32 = segmentIndexAny as? Int32 { return Int(i32) }
                        return nil
                    }()

                    if self.isAudiobookStorageFailure(reason: failureReason, error: err.localizedDescription) {
                        self.handleTransferError([
                            "action": "transferError",
                            "audiobookId": uuid.uuidString,
                            "error": WatchIngestFailureReason.insufficientStorageMessage,
                            "failureReason": WatchIngestFailureReason.insufficientStorage
                        ])
                    }

                    self.sendFileReceiveError(
                        to: uuid,
                        error: err.localizedDescription,
                        failureReason: failureReason,
                        errorCode: nsError.code,
                        segmentIndex: segmentIndex,
                        availableStorageBytes: storageInfo.available,
                        totalStorageBytes: storageInfo.total
                    )
                }
                return
            case .success(let result):
                // Route episode results to dedicated handler
                if result.isEpisode, let episodeId = result.episodeId, let podcastId = result.podcastId {
                    let existingFiles = self.localEpisodeFilenames(for: episodeId)
                    Log.info("📥 EPISODE RECEIPT: episodeId=\(episodeId.uuidString) pendingRemoval=\(self.isEpisodePendingRemoval(episodeId)) existingFiles=\(existingFiles)")

                    // Reject file if user already removed this episode during this session
                    if self.isEpisodePendingRemoval(episodeId) {
                        Log.info("🗑️ EPISODE RECEIPT: Discarding re-delivered file for removed episode \(episodeId.uuidString.prefix(8))")
                        WatchStorageManager.shared.removeFileForEpisodeAsync(id: episodeId)
                        self.sendEpisodeRemovalRequest(episodeId: episodeId, timestamp: Date().timeIntervalSince1970)
                        return
                    }

                    // Store metadata for offline listing
                    let key = "local_episode_meta_\(episodeId.uuidString)"
                    var meta = UserDefaults.standard.dictionary(forKey: key) ?? [:]
                    meta["title"] = file.metadata?["title"] as? String ?? "Episode"
                    meta["podcastTitle"] = file.metadata?["podcastTitle"] as? String ?? "Podcast"
                    meta["podcastId"] = podcastId.uuidString
                    meta["duration"] = file.metadata?["duration"] as? Double ?? 0
                    if let artworkData = Self.episodeArtworkData(from: file.metadata) {
                        self.saveEpisodeArtworkData(artworkData, for: episodeId)
                    }
                    UserDefaults.standard.set(meta, forKey: key)
                    // The new file replaces the old one: a loaded episode keeps playing the old
                    // file, so its ad ranges must wait for a reload (PP-3).
                    self.audioManager.episodeFileReplacedOnDisk(episodeId)
                    // PP-3: ad ranges that came with the file (none from an older phone).
                    if WatchAdRangeStore().applyTransferMetadata(file.metadata, episodeId: episodeId) {
                        self.audioManager.adRangesDidChange(for: [episodeId])
                    }
                    UserDefaults.standard.set(false, forKey: "episode_played_\(episodeId.uuidString)")
                    // A freshly transferred episode is queue-visible again — clear any
                    // archive flag left from a previous Remove swipe.
                    UserDefaults.standard.set(false, forKey: "episode_archived_\(episodeId.uuidString)")

                    // Track podcast -> episodes mapping
                    var episodeIds = UserDefaults.standard.array(forKey: "podcast_episodes_\(podcastId.uuidString)") as? [String] ?? []
                    if !episodeIds.contains(episodeId.uuidString) {
                        episodeIds.append(episodeId.uuidString)
                        UserDefaults.standard.set(episodeIds, forKey: "podcast_episodes_\(podcastId.uuidString)")
                    }

                    self.audioManager.markEpisodeFilePresent(episodeId)
                    self.clearEpisodePendingRemoval(episodeId)
                    Log.info("🎉 EPISODE TRANSFER COMPLETE: Saved \(result.finalURL.lastPathComponent) (\(result.finalSize) bytes)")
                    Log.info("📥 EPISODE RECEIPT: local files now \(self.localEpisodeFilenames(for: episodeId))")

                    // Send confirmation back to iPhone
                    self.sendEpisodeReceivedConfirmation(episodeId: episodeId, fileSize: result.finalSize)

                    // Remove from sync queue
                    self.syncingEpisodeIds.remove(episodeId)
                    self.transferProgressByEpisode.removeValue(forKey: episodeId)
                    self.isSyncing = !(self.syncingBookIds.isEmpty && self.syncingEpisodeIds.isEmpty)

                    // Refresh local episodes list
                    self.refreshLocalEpisodes()
                    return
                }

                // Audiobook result handling
                guard let audiobookId = result.audiobookId else {
                    Log.error("❌ FILE RECEIVE: No audiobookId or episodeId in result")
                    return
                }
                let idString = audiobookId.uuidString
                // Minimal metadata for offline listing.
                self.updateLocalAudiobookMetadata(
                    audiobookId: audiobookId,
                    fileMetadata: file.metadata ?? [:],
                    isSegment: result.isSegment
                )

                // Notify UI
                var info: [String: Any] = ["audiobookId": idString]
                if result.isSegment, let idx = result.segmentIndex { info["segmentIndex"] = idx }
                NotificationCenter.default.post(name: .watchFileReceived, object: nil, userInfo: info)
                NotificationCenter.default.post(name: .watchMessageReceived, object: nil, userInfo: ["action": "transferFinished", "audiobookId": idString])

                self.audioManager.markAudiobookFilePresent(audiobookId)
                Log.info("🎉 FILE TRANSFER COMPLETE: Saved \(result.finalURL.lastPathComponent) (\(result.finalSize) bytes)")

                // Confirmation includes segment index when applicable
                self.sendFileReceivedConfirmation(to: audiobookId, fileSize: result.finalSize, segmentIndex: result.segmentIndex)
            }
        }
    }

    func updateLocalAudiobookMetadata(
        audiobookId: UUID,
        fileMetadata: [String: Any],
        isSegment: Bool
    ) {
        let idString = audiobookId.uuidString
        let key = "local_meta_\(idString)"
        var meta = UserDefaults.standard.dictionary(forKey: key) ?? [:]

        func cleanString(_ value: Any?) -> String? {
            guard let string = value as? String else { return nil }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        let snapshotTitle = WatchPersistenceManager.shared.loadSnapshot(id: audiobookId)?.title
            .flatMap { cleanString($0) }
        let title: String?
        if isSegment {
            title = cleanString(fileMetadata["audiobookTitle"]) ?? snapshotTitle
        } else {
            title = cleanString(fileMetadata["title"])
                ?? cleanString(fileMetadata["audiobookTitle"])
                ?? snapshotTitle
        }

        if let title {
            meta["title"] = sanitizeTitle(title)
        }

        if let author = cleanString(fileMetadata["author"]) {
            meta["author"] = author
        } else if meta["author"] == nil {
            meta["author"] = ""
        }

        if let duration = doubleValue(from: fileMetadata["duration"]), duration > 0 {
            meta["duration"] = duration
        } else if meta["duration"] == nil {
            meta["duration"] = 0.0
        }

        UserDefaults.standard.set(meta, forKey: key)
    }

    func session(_ session: WCSession, didReceiveMessage message: [String : Any]) {
        let action = message["action"] as? String ?? "unknown"

        // Reduce verbosity for high-frequency progress updates
        let isProgressUpdate = action == "segmentProgress"
        let shouldLogVerbose = !isProgressUpdate

        if shouldLogVerbose {
            Log.sync("🎯 DELEGATE CALLED: session(_:didReceiveMessage:) - action: \(action)")
            Log.sync("📨 MESSAGE KEYS: \(message.keys.joined(separator: ", "))")
        }

        // Log key sync-related messages in detail
        if ["transferQueued", "transferStarted", "transferProgress", "transferCompleted", "transferError", "segmentManifest"].contains(action) {
            Log.sync("📨 SYNC MESSAGE DETAILS: \(Log.payloadSummary(message))")
        } else if shouldLogVerbose {
            Log.debug("📨 MESSAGE CONTENT: \(Log.payloadSummary(message))")
        }

        DispatchQueue.main.async {
            self.handleMessage(message)
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String : Any], replyHandler: @escaping ([String : Any]) -> Void) {
        Log.info("🎯 DELEGATE CALLED: session(_:didReceiveMessage:replyHandler:) - keys: \(message.keys.joined(separator: ", "))")
        Log.info("📨 MESSAGE CONTENT: \(Log.payloadSummary(message))")

        let action = message["action"] as? String ?? "unknown"

        // Handle inventory request immediately with proper reply
        if action == "requestFileInventory" {
            Log.info("📊 INVENTORY: Handling file inventory request with immediate reply")

            let fileInfos = WatchStorageManager.shared.getStoredAudioFilesFresh()
            var segmentFiles: [[String: Any]] = []
            var episodeFiles: [[String: Any]] = []

            for fileInfo in fileInfos {
                let filename = fileInfo.name
                if let range = filename.range(of: "_segment_") {
                    let beforeSegment = filename[..<range.lowerBound]
                    let afterSegment = filename[range.upperBound...]

                    if let audiobookId = UUID(uuidString: String(beforeSegment)),
                       let segmentIndex = Int(afterSegment.replacingOccurrences(of: ".m4a", with: "")) {

                        var segmentInfo: [String: Any] = [
                            "audiobookId": audiobookId.uuidString,
                            "segmentIndex": segmentIndex,
                            "filename": filename,
                            "fileSize": fileInfo.size
                        ]
                        if let segmentId = fileInfo.segmentId, !segmentId.isEmpty {
                            segmentInfo["segmentId"] = segmentId
                        }
                        if let checksum = fileInfo.checksum, !checksum.isEmpty {
                            segmentInfo["checksum"] = checksum
                        }
                        segmentFiles.append(segmentInfo)
                    }
                } else if let episodeId = WatchStorageManager.shared.episodeIDString(fromFilename: filename) {
                    let episodeInfo: [String: Any] = [
                        "episodeId": episodeId,
                        "filename": filename,
                        "fileSize": fileInfo.size
                    ]
                    episodeFiles.append(episodeInfo)
                }
            }

            Log.info("📊 INVENTORY: Replying with \(segmentFiles.count) segment files, \(episodeFiles.count) episode files")

            let reply: [String: Any] = [
                "segmentFiles": segmentFiles,
                "episodeFiles": episodeFiles,
                "totalFiles": fileInfos.count,
                "timestamp": Date().timeIntervalSince1970
            ]

            replyHandler(reply)
            return
        }

        if action == "requestDiagnosticLogSnapshot" {
            // Bound the payload: sendMessage replies have a size limit and the local
            // buffer can be far larger. The newest entries are the useful ones.
            let maxBytes = (message["maxBytes"] as? Int) ?? WatchDiagnosticLogSnapshot.defaultMaxBytes
            let logText = DiagnosticLogStore.shared.logTextTail(maxBytes: maxBytes)
            let summary = DiagnosticLogStore.shared.localSummary()
            var reply: [String: Any] = [
                "status": "ok",
                "device": "watch",
                "logText": logText,
                "captureEnabled": summary.isEnabled,
                "totalLineCount": summary.lineCount,
                "totalByteCount": summary.byteCount,
                "timestamp": Date().timeIntervalSince1970
            ]
            for (key, value) in WatchDiagnosticLogSnapshot.deviceFields { reply[key] = value }
            replyHandler(reply)
            return
        }

        // Handle messages that expect replies and call existing message handler
        DispatchQueue.main.async {
            self.handleMessage(message)
        }
        replyHandler(["status": "received"])
    }
    
    func sessionReachabilityDidChange(_ session: WCSession) {
        Log.connectivity("🎯 DELEGATE CALLED: sessionReachabilityDidChange - isReachable: \(session.isReachable)")
        Log.connectivity("📊 REACHABILITY CHANGE:")
        Log.connectivity("   🔗 isReachable: \(session.isReachable) (\(session.isReachable ? "PHONE CONNECTED" : "PHONE DISCONNECTED"))")
        Log.connectivity("   🔗 activationState: \(session.activationState.rawValue)")
        Log.connectivity("   📱 outstandingFileTransfers: \(session.outstandingFileTransfers.count)")
        Log.connectivity("   📱 hasContentPending: \(session.hasContentPending)")
        
        // Log outstanding transfers when reachability changes
        if session.outstandingFileTransfers.count > 0 {
            Log.sync("📋 TRANSFERS DURING REACHABILITY CHANGE:")
            for (index, transfer) in session.outstandingFileTransfers.enumerated() {
                let metadata = transfer.file.metadata ?? [:]
                let audiobookId = metadata["audiobookId"] as? String ?? "unknown"
                let progress = transfer.progress.fractionCompleted
                Log.sync("   \(index + 1). \(transfer.file.fileURL.lastPathComponent) - \(audiobookId) (\(String(format: "%.1f%%", progress * 100)))")
            }
        }

        DispatchQueue.main.async {
            self.updateConnectionStatus()

            if session.isReachable {
                self.pollHeldTransport()
                // Cancel any pending "you're disconnected" banner — connection recovered
                self.unreachableDebounceWorkItem?.cancel()
                self.unreachableDebounceWorkItem = nil
                self.isSyncPausedUnreachable = false
                self.localFilesAvailableOffline = false
                // Ask for playback state first: the watch is often reachable for only
                // ~1-2 s per wrist raise, so the status request must not queue behind
                // confirmations, pending ops, artwork and playlist traffic.
                self.scheduleDelayedStatusRequest()
                self.flushPendingConfirmations()
                self.flushPendingOps()
                self.attemptEpisodeArtworkBackfillIfNeeded()
                self.refreshPlaylistsFromPhoneIfAvailable(force: true, reason: "reachabilityRestored")
            } else {
                // Debounce before showing the disconnected banner. isReachable flaps momentarily
                // during normal BLE fluctuations; only show the banner after a sustained gap.
                self.unreachableDebounceWorkItem?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    self?.handleiPhoneUnreachable()
                }
                self.unreachableDebounceWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: work)
            }
        }
    }
    
    func scheduleDelayedStatusRequest() {
        // Cancel any existing retry work
        connectionRetryWorkItem?.cancel()
        
        // Schedule status request with small delay to ensure session readiness
        let workItem = DispatchWorkItem { [weak self] in
            self?.requestiPhoneStatusWithValidation(origin: .automatic)
        }
        connectionRetryWorkItem = workItem
        // No settle delay: activation and reachability are validated before sending, and
        // reachability windows are short (logs 2026-10-31: ~1-2 s, requests at +0.5 s
        // were lost when the screen dimmed).
        DispatchQueue.main.async(execute: workItem)
    }
    
    func requestiPhoneStatusWithValidation(force: Bool = false, origin: StatusRequestOrigin = .automatic) {
        let payload = buildStatusRequestPayload()
        guard !shouldSkipStatusRequest(for: origin, reason: "validatedReachability", payload: payload) else { return }
        guard let session = session else {
            Log.info("⌚ Cannot request status - no session")
            return
        }
        
        // Validate session state before requesting status
        guard session.activationState == .activated else {
            Log.info("⌚ Session not activated (state: \(session.activationState.rawValue)), skipping status request")
            return
        }
        
        guard session.isReachable else {
            Log.info("⌚ iPhone not reachable, skipping status request")
            return
        }
        guard shouldSendStatusRequest(force: force, reason: "validatedReachability") else { return }
        
        Log.connectivity("⌚📱 VALIDATED REACHABILITY: Requesting current status")

        enqueueDurableProgressBackupIfNeeded(payload: payload, session: session)

        session.sendMessage(payload, replyHandler: { reply in
            Log.connectivity("⌚📱 STATUS ACK RECEIVED: keys: \(Array(reply.keys))")
            DispatchQueue.main.async { [weak self] in
                self?.pendingInitialProgressReconciliation = false
                self?.connectionRetryCount = 0 // Reset retry count on success
                self?.handleMessage(reply)
            }
        }, errorHandler: { [weak self] error in
            Log.error("⌚❌ REQUEST STATUS ERROR: \(error.localizedDescription)")
            DispatchQueue.main.async {
                self?.pendingInitialProgressReconciliation = false
                self?.handleStatusRequestError(error, origin: origin)
            }
        })
    }
    
    func handleiPhoneUnreachable() {
        // When iPhone becomes unreachable, update connection status but don't automatically switch modes
        // This prevents race conditions during user actions like playPause()
        Log.connectivity("⌚📱 IPHONE UNREACHABLE: Connection lost, staying in current mode")

        if let book = currentAudiobook, audioManager.hasLocalAudioFile(for: book.id) {
            Log.connectivity("⌚📱 LOCAL FILE AVAILABLE: audiobookId=\(book.id.uuidString) - suppressing passive fallback banner")
        }
        localFilesAvailableOffline = false

        // Reset retry count when connection is lost
        connectionRetryCount = 0

        // WCSession file transfers keep flowing through the system daemon while the
        // phone is unreachable, so wiping per-item state here makes progress vanish
        // and content later appear "from nowhere" (M2). Keep the per-item maps, stop
        // the active spinner, and mark the pause; the reachability-restore path
        // re-requests status and reconciles the real state.
        if isSyncing {
            Log.sync("⌚📱 IPHONE UNREACHABLE: Pausing sync UI, keeping per-item state (\(syncingBookIds.count) books, \(syncingEpisodeIds.count) episodes)")
            transferRetryWorkItems.values.forEach { $0.cancel() }
            transferRetryWorkItems.removeAll()
            isSyncing = false
            isSyncPausedUnreachable = true
        }
    }

    func offerLocalPlaybackFallbackIfAvailable(reason: String) {
        guard mode == .remote, let book = currentAudiobook else {
            localFilesAvailableOffline = false
            return
        }

        guard audioManager.hasLocalAudioFile(for: book.id) else {
            localFilesAvailableOffline = false
            return
        }

        Log.connectivity("⌚📱 LOCAL PLAYBACK FALLBACK AVAILABLE: reason=\(reason), audiobookId=\(book.id.uuidString)")
        localFilesAvailableOffline = true
    }
    
    // MARK: - Additional WCSessionDelegate Methods (for comprehensive logging)
    
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String : Any]) {
        DispatchQueue.main.async {
            Log.info("🎯 DELEGATE CALLED: session(_:didReceiveUserInfo:) - keys: \(userInfo.keys.joined(separator: ", "))")

            var enriched = userInfo
            enriched["delivery"] = "userInfo"
            self.handleMessage(enriched)

            if let idString = (userInfo["audiobookId"] as? String) ?? (userInfo["audiobook"] as? [String: Any])?["id"] as? String,
               let uuid = UUID(uuidString: idString) {
                if let currentTime = userInfo["currentTime"] as? Double {
                    let authoredAt = (userInfo["sentAt"] as? Double) ?? (userInfo["timestamp"] as? Double)
                    self.lastRemoteTimeByBook[uuid] = currentTime
                    self.throttledPersistRemotePosition(currentTime, for: uuid, force: true, authoredAt: authoredAt)
                }
            }
        }
    }

    func persistRemoteAudiobookPosition(_ currentTime: Double, for audiobookId: UUID, authoredAt: Double? = nil) {
        UserDefaults.standard.set(currentTime, forKey: "position_\(audiobookId.uuidString)")
        // Stamp with the phone's authoring time when known so cross-device
        // last-writer-wins compares like with like (P1).
        UserDefaults.standard.set(authoredAt ?? Date().timeIntervalSince1970, forKey: "position_updated_\(audiobookId.uuidString)")
    }

    func storeIPhoneContinueListening(_ items: [[String: Any]]) {
        UserDefaults.standard.set(items, forKey: "iphone_continue_listening")
    }

    func loadIPhoneContinueListening() -> [[String: Any]] {
        return UserDefaults.standard.array(forKey: "iphone_continue_listening") as? [[String: Any]] ?? []
    }

    /// Persists the iPhone's On Deck list so the Watch's own On Deck screen can render
    /// offline. The Watch screen intersects this with episodes actually downloaded, so
    /// storing the full phone list costs nothing and keeps membership fresh between
    /// authoritative-library payloads.
    func storeIPhoneOnDeck(_ items: [[String: Any]]) {
        UserDefaults.standard.set(items, forKey: "iphone_on_deck")
    }

    func loadIPhoneOnDeck() -> [[String: Any]] {
        return UserDefaults.standard.array(forKey: "iphone_on_deck") as? [[String: Any]] ?? []
    }

    func storePlaylists(_ raw: [[String: Any]]) {
        UserDefaults.standard.set(raw, forKey: storedPlaylistsKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: storedPlaylistsUpdatedAtKey)
        playlists = raw.map { WatchPlaylistSummary(from: $0) }
    }

    func loadStoredPlaylists() -> [[String: Any]] {
        UserDefaults.standard.array(forKey: storedPlaylistsKey) as? [[String: Any]] ?? []
    }

    func restorePlaylists() {
        playlists = loadStoredPlaylists().map { WatchPlaylistSummary(from: $0) }
    }

    func refreshPlaylistsFromPhoneIfAvailable(force: Bool = false, reason: String) {
        if let message = interactivePhoneRequestAvailabilityMessage() {
            Log.info("⌚ Skipping playlist refresh (\(reason)): \(message)")
            return
        }

        let now = Date().timeIntervalSince1970
        if isPlaylistRefreshInFlight {
            Log.info("⌚ Skipping playlist refresh (\(reason)): request already in flight")
            return
        }
        if !force && now - lastPlaylistRefreshRequestedAt < playlistRefreshRequestMinInterval {
            Log.info("⌚ Skipping playlist refresh (\(reason)): last successful refresh \(String(format: "%.1f", now - lastPlaylistRefreshRequestedAt))s ago")
            return
        }
        isPlaylistRefreshInFlight = true

        let activeSession = session ?? WCSession.default
        activeSession.sendMessage(
            ["action": "requestPlaylists", "timestamp": now],
            replyHandler: { [weak self] reply in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isPlaylistRefreshInFlight = false
                    guard let raw = reply["playlists"] as? [[String: Any]] else {
                        Log.info("⌚ Playlist refresh reply missing playlists (\(reason))")
                        return
                    }
                    self.lastPlaylistRefreshRequestedAt = Date().timeIntervalSince1970
                    self.storePlaylists(raw)
                    self.refreshLocalEpisodes()
                    Log.info("⌚ Refreshed playlists from iPhone (\(reason)): \(raw.count)")
                }
            },
            errorHandler: { [weak self] error in
                DispatchQueue.main.async {
                    self?.isPlaylistRefreshInFlight = false
                    Log.info("⌚ Playlist refresh failed (\(reason)): \(error.localizedDescription)")
                }
            }
        )
    }

    /// Persists position for a remotely-playing audiobook to local UserDefaults.
    /// Throttled: only writes when position has moved ≥30s since last write (avoids per-tick noise).
    /// Pass force: true to bypass the threshold (e.g. on mode switch).
    /// `authoredAt` is the phone's authoring timestamp (payload `sentAt`); a write older than
    /// the locally stored one is rejected so out-of-order ticks can't move the resume
    /// position backwards (P1). The stored timestamp records authoring time, not receipt time.
    func throttledPersistRemotePosition(_ currentTime: Double, for audiobookId: UUID, force: Bool = false, authoredAt: Double? = nil) {
        guard currentTime > 0 else { return }
        if let authoredAt {
            let storedUpdatedAt = UserDefaults.standard.double(forKey: "position_updated_\(audiobookId.uuidString)")
            if storedUpdatedAt > 0, authoredAt < storedUpdatedAt {
                Log.info("⌚ Rejected stale remote position \(Int(currentTime))s for \(audiobookId.uuidString.prefix(8)) (authored \(String(format: "%.0f", storedUpdatedAt - authoredAt))s before stored)")
                return
            }
        }
        let lastPersisted = lastPersistedRemotePositionByBook[audiobookId] ?? -remotePositionPersistThreshold
        guard force || abs(currentTime - lastPersisted) >= remotePositionPersistThreshold else { return }
        persistRemoteAudiobookPosition(currentTime, for: audiobookId, authoredAt: authoredAt)
        lastPersistedRemotePositionByBook[audiobookId] = currentTime
        Log.info("⌚ Persisted remote position \(Int(currentTime))s for \(audiobookId.uuidString.prefix(8)) (force=\(force))")
    }

    /// Persists position for a remotely-playing episode to local UserDefaults, but only if:
    /// 1. The episode has a local audio file on the Watch (so Continue Listening can use it).
    /// 2. The position has moved ≥30s since last write (throttle — avoids per-tick noise).
    /// Pass force: true to bypass the threshold (e.g. on mode switch).
    /// `authoredAt`: see `throttledPersistRemotePosition` — same P1 staleness gate.
    func persistRemoteEpisodePositionIfLocal(_ currentTime: Double, for episodeId: UUID, force: Bool = false, authoredAt: Double? = nil) {
        guard currentTime > 0 else { return }
        if let authoredAt {
            let storedUpdatedAt = UserDefaults.standard.double(forKey: "episode_position_updated_\(episodeId.uuidString)")
            if storedUpdatedAt > 0, authoredAt < storedUpdatedAt {
                Log.info("⌚ Rejected stale remote episode position \(Int(currentTime))s for \(episodeId.uuidString.prefix(8))")
                return
            }
        }
        let lastPersisted = lastPersistedRemotePositionByEpisode[episodeId] ?? -remotePositionPersistThreshold
        guard force || abs(currentTime - lastPersisted) >= remotePositionPersistThreshold else { return }
        guard audioManager.hasLocalEpisodeFile(for: episodeId) else { return }
        UserDefaults.standard.set(currentTime, forKey: "episode_position_\(episodeId.uuidString)")
        UserDefaults.standard.set(authoredAt ?? Date().timeIntervalSince1970, forKey: "episode_position_updated_\(episodeId.uuidString)")
        lastPersistedRemotePositionByEpisode[episodeId] = currentTime
        Log.info("⌚ Persisted remote episode position \(Int(currentTime))s for \(episodeId.uuidString.prefix(8)) (force=\(force))")
    }
    
    func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        DispatchQueue.main.async {
            Log.info("🎯 DELEGATE CALLED: session(_:didFinish userInfoTransfer:error:) - error: \(String(describing: error))")
        }
    }
    
    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String : Any]) {
        Log.info("🎯 DELEGATE CALLED: session(_:didReceiveApplicationContext:) - keys: \(applicationContext.keys.joined(separator: ", "))")
        // Process application context similar to regular messages (may include audiobook + bookmarks)
        DispatchQueue.main.async {
            self.handleMessage(applicationContext)
        }
    }
    
    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        DispatchQueue.main.async {
            Log.info("🎯🎯🎯 DELEGATE CALLED: session(_:didFinish fileTransfer:error:) - FILE TRANSFER FINISHED!")
            Log.info("📁 File URL: \(String(describing: fileTransfer.file.fileURL))")
            Log.info("❌ Error: \(String(describing: error))")
            Log.info("📊 Transfer progress: \(fileTransfer.progress.fractionCompleted)")
            Log.info("📊 Transfer metadata: \(String(describing: fileTransfer.file.metadata))")

            if let error = error {
                Log.error("🚨 FILE TRANSFER ERROR: \(error.localizedDescription)")
                Log.error("🚨 ERROR DOMAIN: \((error as NSError).domain)")
                Log.error("🚨 ERROR CODE: \((error as NSError).code)")
            } else {
                Log.info("✅ FILE TRANSFER SUCCESS: No error reported")
            }

            // Log session state after transfer completion
            Log.info("📊 POST-TRANSFER SESSION STATE:")
            Log.info("   🔗 isReachable: \(session.isReachable)")
            Log.info("   📱 outstandingTransfers: \(session.outstandingFileTransfers.count)")
        }
    }

    /// Send confirmation to iPhone that file was received successfully

    // MARK: - Persistence of last audiobook (including bookmarks)
    func persistWatchSnapshot(_ book: WatchAudiobook) {
        do {
            try WatchPersistenceManager.shared.saveSnapshot(book)
        } catch {
            Log.error("⌚ Failed to persist watch snapshot for \(book.id.uuidString): \(error.localizedDescription)")
        }
    }

    func persistWatchSnapshotAsync(_ book: WatchAudiobook) {
        Task.detached {
            do {
                try await WatchPersistenceManager.shared.saveSnapshotAsync(book)
            } catch {
                Log.error("⌚ Failed to persist watch snapshot for \(book.id.uuidString): \(error.localizedDescription)")
            }
        }
    }

    func persistCurrentAudiobook() {
        guard let book = currentAudiobook else { return }
        persistBookSync(book)
    }

    /// Persists the given audiobook to UserDefaults off the main actor.
    /// Use this from background contexts to avoid blocking the UI thread with flash writes.
    func persistBookAsync(_ book: WatchAudiobook) async {
        persistBookSync(book)
    }

    /// Synchronous dict-build + UserDefaults write.  Call only from a background queue
    /// or from persistBookAsync; do not call directly from @MainActor hot paths.
    private func persistBookSync(_ book: WatchAudiobook) {
        // Build a property-list-safe dictionary (no NSNull)
        var dict: [String: Any] = [
            "id": book.id.uuidString,
            "duration": book.duration,
            "isCompleted": book.isCompleted
        ]
        if let t = book.title, !t.isEmpty { dict["title"] = t }
        if let a = book.author, !a.isEmpty { dict["author"] = a }
        if let d = book.lastPlayedDate { dict["lastPlayedDate"] = d.timeIntervalSince1970 }
        if let d = book.dateAdded { dict["dateAdded"] = d.timeIntervalSince1970 }

        if !book.chapters.isEmpty {
            dict["chapters"] = book.chapters.map { ch in
                [
                    "id": ch.id.uuidString,
                    "title": ch.title,
                    "startTime": ch.startTime,
                    "duration": ch.duration
                ]
            }
        }
        if book.hasBookmarkPayload || !book.bookmarks.isEmpty {
            dict["bookmarks"] = book.bookmarks.map { bm in
                [
                    "id": bm.id.uuidString,
                    "title": bm.title,
                    "note": bm.note,
                    "position": bm.position,
                    "createdDate": bm.createdDate.timeIntervalSince1970
                ]
            }
        }
        if !book.segments.isEmpty {
            dict["segments"] = book.segments.map { s in
                var seg: [String: Any] = [
                    "id": s.id.uuidString,
                    "segmentIndex": s.segmentIndex,
                    "startTime": s.startTime,
                    "duration": s.duration,
                    "fileSize": s.fileSize,
                    "isChapterBased": s.isChapterBased
                ]
                if let t = s.title, !t.isEmpty { seg["title"] = t }
                if let ct = s.chapterTitle, !ct.isEmpty { seg["chapterTitle"] = ct }
                if let checksum = s.checksum, !checksum.isEmpty { seg["checksum"] = checksum }
                return seg
            }
        }

        UserDefaults.standard.set(dict, forKey: lastAudiobookKey)
        Log.info("💾 Persisted last audiobook (with bookmarks) to UserDefaults")
    }

    func restoreLastAudiobook() {
        guard let dict = UserDefaults.standard.dictionary(forKey: lastAudiobookKey) as? [String: Any] else { return }
        let restored = WatchAudiobook(from: dict)
        // Require at least a title or some identity to avoid junk
        guard let title = restored.title, !title.isEmpty else { return }
        currentAudiobook = restored

        // Restore last-known position so the player shows progress even before
        // the iPhone sends a fresh status update.
        let savedPosition = UserDefaults.standard.double(forKey: "position_\(restored.id.uuidString)")
        if savedPosition > 0, restored.duration > 0 {
            duration = restored.duration
            progress = min(1, savedPosition / restored.duration)
            formattedTime = formatTime(savedPosition)
        }

        Log.info("♻️ Restored last audiobook from UserDefaults: \(title)")
    }

    func restoreLaunchPlaybackContextIfNeeded() {
        guard let book = currentAudiobook else { return }
        let preferredMode = loadPreferredMode(for: book.id)
        guard preferredMode == .local, audioManager.hasLocalAudioFile(for: book.id) else { return }

        mode = .local
        audioManager.isLocalPlaybackMode = true
        WatchMediaPlayerManager.shared.activate()

        let savedPosition = UserDefaults.standard.double(forKey: "position_\(book.id.uuidString)")
        if savedPosition > 0 {
            duration = max(book.duration, 0)
            progress = duration > 0 ? min(1, savedPosition / duration) : 0
            formattedTime = formatTime(savedPosition)
            pendingInitialProgressReconciliation = true
        }

        // The above only restores display state (duration/progress) for an instant player
        // screen. Without this, queuePlayer stays nil and play() silently no-ops.
        audioManager.loadAudiobook(book, startAt: savedPosition > 0 ? savedPosition : nil)

        Log.info("♻️ Restored local playback context for \(book.id.uuidString.prefix(8)) at \(Int(savedPosition))s")
    }

    func sendFileReceivedConfirmation(to audiobookId: UUID, fileSize: Int64, segmentIndex: Int? = nil) {
        let storageInfo = WatchStorageManager.shared.getActualDeviceStorageInfo()
        let payloadBase: [String: Any] = [
            "action": "fileReceivedConfirmation",
            "audiobookId": audiobookId.uuidString,
            "fileSize": fileSize,
            "availableStorageBytes": storageInfo.available,
            "totalStorageBytes": storageInfo.total,
            "timestamp": Date().timeIntervalSince1970,
            "status": "success"
        ]
        var message = payloadBase
        if let idx = segmentIndex { message["segmentIndex"] = idx }

        // Use transferUserInfo for reliable delivery and sendMessage for immediacy when reachable
        if let session = session {
            _ = session.transferUserInfo(message)
            if session.isReachable {
                Log.info("📤 SENDING CONFIRMATION: Notifying iPhone of successful file receipt (immediate)")
                session.sendMessage(message, replyHandler: nil) { [weak self] error in
                    Log.error("❌ CONFIRMATION SEND FAILED: \(error.localizedDescription)")
                    self?.enqueuePendingMessage(message)
                }
            } else {
                Log.info("📤 ENQUEUED CONFIRMATION via transferUserInfo (unreachable)")
            }
        } else {
            enqueuePendingMessage(message)
        }
    }

    /// Send error notification to iPhone if file receive failed
    func sendFileReceiveError(
        to audiobookId: UUID,
        error: String,
        failureReason: String? = nil,
        errorCode: Int? = nil,
        segmentIndex: Int? = nil,
        availableStorageBytes: Int64? = nil,
        totalStorageBytes: Int64? = nil
    ) {
        var message: [String: Any] = [
            "action": "fileReceiveError",
            "audiobookId": audiobookId.uuidString,
            "error": error,
            "timestamp": Date().timeIntervalSince1970,
            "status": "failed"
        ]

        if let failureReason {
            message["failureReason"] = failureReason
        }

        if let errorCode {
            message["errorCode"] = errorCode
        }

        if let segmentIndex {
            message["segmentIndex"] = segmentIndex
        }

        if let availableStorageBytes {
            message["availableStorageBytes"] = availableStorageBytes
        }

        if let totalStorageBytes {
            message["totalStorageBytes"] = totalStorageBytes
        }

        if let session = session {
            _ = session.transferUserInfo(message)
            if session.isReachable {
                Log.info("📤 SENDING ERROR: Notifying iPhone of file receive failure (immediate)")
                session.sendMessage(message, replyHandler: nil) { [weak self] error in
                    Log.error("❌ ERROR SEND FAILED: \(error.localizedDescription)")
                    self?.enqueuePendingMessage(message)
                }
            } else {
                Log.info("📤 ENQUEUED ERROR via transferUserInfo (unreachable)")
            }
        } else {
            enqueuePendingMessage(message)
        }
    }

    // MARK: - Episode File Transfer Confirmations

    func sendEpisodeReceivedConfirmation(episodeId: UUID, fileSize: Int64) {
        let storageInfo = WatchStorageManager.shared.getActualDeviceStorageInfo()
        let message: [String: Any] = [
            "action": "episodeReceivedConfirmation",
            "episodeId": episodeId.uuidString,
            "fileSize": fileSize,
            "availableStorageBytes": storageInfo.available,
            "totalStorageBytes": storageInfo.total,
            "timestamp": Date().timeIntervalSince1970,
            "status": "success"
        ]
        // Dual delivery: transferUserInfo for reliability + sendMessage if reachable
        if let session = session {
            _ = session.transferUserInfo(message)
            if session.isReachable {
                Log.info("📤 SENDING EPISODE CONFIRMATION: Notifying iPhone of successful episode receipt (immediate)")
                session.sendMessage(message, replyHandler: nil) { [weak self] error in
                    Log.error("❌ EPISODE CONFIRMATION SEND FAILED: \(error.localizedDescription)")
                    self?.enqueuePendingMessage(message)
                }
            } else {
                Log.info("📤 ENQUEUED EPISODE CONFIRMATION via transferUserInfo (unreachable)")
            }
        } else {
            enqueuePendingMessage(message)
        }
    }

    func sendEpisodeReceiveError(
        episodeId: UUID,
        error: String,
        failureReason: String? = nil,
        errorCode: Int? = nil,
        availableStorageBytes: Int64? = nil,
        totalStorageBytes: Int64? = nil
    ) {
        var message: [String: Any] = [
            "action": "episodeReceiveError",
            "episodeId": episodeId.uuidString,
            "error": error,
            "timestamp": Date().timeIntervalSince1970
        ]
        if let failureReason { message["failureReason"] = failureReason }
        if let errorCode { message["errorCode"] = errorCode }
        if let availableStorageBytes { message["availableStorageBytes"] = availableStorageBytes }
        if let totalStorageBytes { message["totalStorageBytes"] = totalStorageBytes }
        if let session = session {
            _ = session.transferUserInfo(message)
            if session.isReachable {
                Log.info("📤 SENDING EPISODE ERROR: Notifying iPhone of episode receive failure (immediate)")
                session.sendMessage(message, replyHandler: nil) { [weak self] error in
                    Log.error("❌ EPISODE ERROR SEND FAILED: \(error.localizedDescription)")
                    self?.enqueuePendingMessage(message)
                }
            } else {
                Log.info("📤 ENQUEUED EPISODE ERROR via transferUserInfo (unreachable)")
            }
        } else {
            enqueuePendingMessage(message)
        }
    }

    // MARK: - Eviction Notifications

    /// Tell the iPhone a synced audiobook file was evicted by local storage cleanup, so it can
    /// flip its "synced" state back to queued immediately instead of waiting for the next
    /// reachable reconcile pass.
    func sendFileEvictedNotification(audiobookId: UUID, segmentIndex: Int? = nil) {
        var message: [String: Any] = [
            "action": "fileEvicted",
            "audiobookId": audiobookId.uuidString,
            "timestamp": Date().timeIntervalSince1970
        ]
        if let segmentIndex { message["segmentIndex"] = segmentIndex }

        if let session = session {
            _ = session.transferUserInfo(message)
            if session.isReachable {
                Log.info("📤 SENDING EVICTION: Notifying iPhone a synced file was evicted (immediate)")
                session.sendMessage(message, replyHandler: nil) { [weak self] error in
                    Log.error("❌ EVICTION SEND FAILED: \(error.localizedDescription)")
                    self?.enqueuePendingMessage(message)
                }
            } else {
                Log.info("📤 ENQUEUED EVICTION via transferUserInfo (unreachable)")
            }
        } else {
            enqueuePendingMessage(message)
        }
    }

    /// Same as `sendFileEvictedNotification` but for a synced podcast episode.
    func sendEpisodeEvictedNotification(episodeId: UUID) {
        let message: [String: Any] = [
            "action": "episodeEvicted",
            "episodeId": episodeId.uuidString,
            "timestamp": Date().timeIntervalSince1970
        ]

        if let session = session {
            _ = session.transferUserInfo(message)
            if session.isReachable {
                Log.info("📤 SENDING EPISODE EVICTION: Notifying iPhone a synced episode was evicted (immediate)")
                session.sendMessage(message, replyHandler: nil) { [weak self] error in
                    Log.error("❌ EPISODE EVICTION SEND FAILED: \(error.localizedDescription)")
                    self?.enqueuePendingMessage(message)
                }
            } else {
                Log.info("📤 ENQUEUED EPISODE EVICTION via transferUserInfo (unreachable)")
            }
        } else {
            enqueuePendingMessage(message)
        }
    }

    nonisolated static func episodeArtworkData(from metadata: [String: Any]?) -> Data? {
        guard let metadata else { return nil }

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

    nonisolated static func episodeArtworkURL(for episodeId: UUID) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = docs.appendingPathComponent("EpisodeArtwork", isDirectory: true)
        return directory.appendingPathComponent(episodeId.uuidString).appendingPathExtension("bin")
    }

    func saveEpisodeArtworkData(_ data: Data, for episodeId: UUID) {
        guard !data.isEmpty else { return }
        let url = Self.episodeArtworkURL(for: episodeId)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            Log.error("⌚ Failed to persist episode artwork for \(episodeId): \(error.localizedDescription)")
        }
    }

    nonisolated static func loadEpisodeArtworkData(for episodeId: UUID) -> Data? {
        try? Data(contentsOf: Self.episodeArtworkURL(for: episodeId))
    }

    func removeEpisodeArtworkData(for episodeId: UUID) {
        try? FileManager.default.removeItem(at: Self.episodeArtworkURL(for: episodeId))
    }

    func migrateEpisodeArtworkOutOfUserDefaultsIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: episodeArtworkMigrationCompletedKey) else { return }

        let defaults = UserDefaults.standard
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let files = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) else {
            return
        }

        let episodeIds = files.compactMap { file -> UUID? in
            let name = file.lastPathComponent
            guard name.hasPrefix("episode_") else { return nil }
            let base = (name as NSString).deletingPathExtension
            let idString = String(base.dropFirst("episode_".count))
            return UUID(uuidString: idString)
        }

        var migratedCount = 0
        for episodeId in episodeIds {
            let key = "local_episode_meta_\(episodeId.uuidString)"
            guard var meta = defaults.dictionary(forKey: key) else { continue }

            if let artworkData = Self.episodeArtworkData(from: meta) {
                saveEpisodeArtworkData(artworkData, for: episodeId)
            }

            let removedArtworkData = meta.removeValue(forKey: "artworkData") != nil
            let removedArtwork = meta.removeValue(forKey: "artwork") != nil
            guard removedArtworkData || removedArtwork else { continue }

            defaults.set(meta, forKey: key)
            migratedCount += 1
        }

        defaults.set(true, forKey: episodeArtworkMigrationCompletedKey)
        if migratedCount > 0 {
            Log.info("⌚ Migrated episode artwork out of UserDefaults for \(migratedCount) episode(s)")
        }
    }

    func attemptEpisodeArtworkBackfillIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: episodeArtworkBackfillCompletedKey) else { return }
        guard !isEpisodeArtworkBackfillInFlight else { return }
        guard let session = session,
              session.activationState == .activated,
              session.isReachable else { return }

        if episodeArtworkBackfillPendingIDs.isEmpty {
            episodeArtworkBackfillPendingIDs = collectEpisodeIDsMissingArtwork()
        }

        guard !episodeArtworkBackfillPendingIDs.isEmpty else {
            UserDefaults.standard.set(true, forKey: episodeArtworkBackfillCompletedKey)
            Log.info("⌚ Episode artwork backfill completed (nothing missing)")
            return
        }

        let batchSize = 4
        let batch = Array(episodeArtworkBackfillPendingIDs.prefix(batchSize))
        let requestedIDs = Set(batch)
        isEpisodeArtworkBackfillInFlight = true

        let payload: [String: Any] = [
            "action": "requestEpisodeArtworkBackfill",
            "episodeIds": batch.map(\.uuidString),
            "timestamp": Date().timeIntervalSince1970
        ]

        session.sendMessage(payload, replyHandler: { [weak self] reply in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isEpisodeArtworkBackfillInFlight = false

                var updatedCount = 0
                for (episodeId, artworkData) in self.parseEpisodeArtworkEntries(from: reply) {
                    let key = "local_episode_meta_\(episodeId.uuidString)"
                    var meta = UserDefaults.standard.dictionary(forKey: key) ?? [:]
                    self.saveEpisodeArtworkData(artworkData, for: episodeId)
                    UserDefaults.standard.set(meta, forKey: key)
                    updatedCount += 1
                }

                self.episodeArtworkBackfillPendingIDs.removeAll { requestedIDs.contains($0) }

                if updatedCount > 0 {
                    self.refreshLocalEpisodes()
                    NotificationCenter.default.post(name: .watchSyncStatusChanged, object: nil)
                    Log.info("⌚ Episode artwork backfill updated \(updatedCount) episode(s)")
                }

                if self.episodeArtworkBackfillPendingIDs.isEmpty {
                    UserDefaults.standard.set(true, forKey: self.episodeArtworkBackfillCompletedKey)
                    Log.info("⌚ Episode artwork backfill completed")
                } else {
                    self.attemptEpisodeArtworkBackfillIfNeeded()
                }
            }
        }, errorHandler: { [weak self] error in
            DispatchQueue.main.async {
                self?.isEpisodeArtworkBackfillInFlight = false
                Log.error("⌚ Episode artwork backfill request failed: \(error.localizedDescription)")
            }
        })
    }

    func collectEpisodeIDsMissingArtwork() -> [UUID] {
        let ids: [UUID]
        if !localEpisodes.isEmpty {
            ids = localEpisodes.map(\.id)
        } else {
            ids = loadLocalEpisodes().map(\.id)
        }
        var missing: [UUID] = []
        missing.reserveCapacity(ids.count)

        for episodeId in ids {
            let key = "local_episode_meta_\(episodeId.uuidString)"
            let meta = UserDefaults.standard.dictionary(forKey: key)
            if Self.loadEpisodeArtworkData(for: episodeId) == nil && Self.episodeArtworkData(from: meta) == nil {
                missing.append(episodeId)
            }
        }

        return missing.sorted { $0.uuidString < $1.uuidString }
    }

    func parseEpisodeArtworkEntries(from reply: [String: Any]) -> [(UUID, Data)] {
        guard let entries = reply["episodeArtwork"] as? [[String: Any]] else { return [] }

        var parsed: [(UUID, Data)] = []
        parsed.reserveCapacity(entries.count)

        for entry in entries {
            guard let idString = entry["episodeId"] as? String,
                  let episodeId = UUID(uuidString: idString),
                  let artworkData = Self.episodeArtworkData(from: entry) else {
                continue
            }
            parsed.append((episodeId, artworkData))
        }

        return parsed
    }

    // MARK: - Local Episode Management

    /// Reloads the local episode list without ever blocking the main thread.
    ///
    /// The disk work — directory enumeration, per-file stat, and artwork blob reads — runs on a
    /// detached background task; only the finished `[WatchEpisode]` is published back on the main
    /// actor. This path fires on WatchConnectivity reconnect (authoritative-library payload) and
    /// on view `.onAppear`, so keeping the I/O off the main actor is what prevents the multi-second
    /// touch-unresponsiveness after the watch has been idle.
    func refreshLocalEpisodes() {
        Task { [weak self] in
            let episodes = await Self.scanLocalEpisodesOffMainActor()
            await MainActor.run { [weak self] in
                self?.localEpisodes = episodes
            }
        }
    }

    /// Synchronous main-actor variant retained for the few callers that need an immediate result.
    /// Prefer `loadLocalEpisodesAsync()` on any path that can await, and never call this from a
    /// wake/reconnect hot path — it performs blocking disk I/O on the main thread.
    func loadLocalEpisodes() -> [WatchEpisode] {
        Self.scanLocalEpisodes()
    }

    /// Background-safe episode load. Awaitable variant for callers that can suspend instead of
    /// blocking the main actor.
    func loadLocalEpisodesAsync() async -> [WatchEpisode] {
        await Self.scanLocalEpisodesOffMainActor()
    }

    /// Runs the episode disk scan on a detached background task, hopping off the main actor.
    private static func scanLocalEpisodesOffMainActor() async -> [WatchEpisode] {
        await Task.detached(priority: .userInitiated) {
            scanLocalEpisodes()
        }.value
    }

    /// Pure disk/UserDefaults scan of local episode files. `nonisolated` so it can run on any
    /// executor — it touches no main-actor state.
    nonisolated static func scanLocalEpisodes() -> [WatchEpisode] {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let files = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) else {
            return []
        }

        var fileUpdatedAtByEpisode: [UUID: Date] = [:]

        for file in files {
            let name = file.lastPathComponent
            guard name.hasPrefix("episode_") else { continue }
            let base = (name as NSString).deletingPathExtension
            let idString = String(base.dropFirst("episode_".count))
            guard let episodeId = UUID(uuidString: idString) else { continue }

            let resourceValues = try? file.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let fileUpdatedAt = resourceValues?.contentModificationDate ?? resourceValues?.creationDate ?? Date.distantPast

            if let existing = fileUpdatedAtByEpisode[episodeId] {
                fileUpdatedAtByEpisode[episodeId] = max(existing, fileUpdatedAt)
            } else {
                fileUpdatedAtByEpisode[episodeId] = fileUpdatedAt
            }
        }

        var episodesWithActivity: [(episode: WatchEpisode, activity: Date)] = []

        for (episodeId, fileUpdatedAt) in fileUpdatedAtByEpisode {
            let idString = episodeId.uuidString
            guard !UserDefaults.standard.bool(forKey: "episode_played_\(idString)") else { continue }
            let meta = UserDefaults.standard.dictionary(forKey: "local_episode_meta_\(idString)")
            let title = meta?["title"] as? String ?? "Episode"
            let podcastTitle = meta?["podcastTitle"] as? String
            let podcastIdString = meta?["podcastId"] as? String ?? ""
            let podcastId = UUID(uuidString: podcastIdString) ?? UUID()
            let duration = meta?["duration"] as? Double ?? 0
            let artworkData = Self.loadEpisodeArtworkData(for: episodeId) ?? Self.episodeArtworkData(from: meta)
            let currentTime = UserDefaults.standard.double(forKey: "episode_position_\(idString)")
            let positionUpdatedAtTimestamp = UserDefaults.standard.double(forKey: "episode_position_updated_\(idString)")
            let positionUpdatedAt = positionUpdatedAtTimestamp > 0 ? Date(timeIntervalSince1970: positionUpdatedAtTimestamp) : Date.distantPast
            let activity = max(fileUpdatedAt, positionUpdatedAt)

            let episode = WatchEpisode(
                id: episodeId,
                podcastId: podcastId,
                title: title,
                podcastTitle: podcastTitle,
                duration: duration,
                currentTime: currentTime,
                artworkData: artworkData
            )
            episodesWithActivity.append((episode: episode, activity: activity))
        }

        let sortedEpisodes = episodesWithActivity.sorted { lhs, rhs in
            if lhs.activity != rhs.activity {
                return lhs.activity > rhs.activity
            }
            let leftPodcast = lhs.episode.podcastTitle ?? ""
            let rightPodcast = rhs.episode.podcastTitle ?? ""
            let podcastOrder = leftPodcast.localizedCaseInsensitiveCompare(rightPodcast)
            if podcastOrder != .orderedSame {
                return podcastOrder == .orderedAscending
            }
            return lhs.episode.title.localizedCaseInsensitiveCompare(rhs.episode.title) == .orderedAscending
        }

        let localEpisodeFiles = files
            .map(\.lastPathComponent)
            .filter { $0.hasPrefix("episode_") }
            .sorted()
        Log.debug("📚 LOCAL EPISODES RELOAD: found \(sortedEpisodes.count) episodes from files \(localEpisodeFiles)")

        return sortedEpisodes.map(\.episode)
    }

    func deleteLocalEpisode(_ episode: WatchEpisode) {
        Log.info("🗑️ DELETE LOCAL EPISODE: episodeId=\(episode.id.uuidString) title='\(episode.title)'")

        audioManager.invalidateEpisodeFileCache(for: episode.id)
        removeEpisodeArtworkData(for: episode.id)
        UserDefaults.standard.removeObject(forKey: "local_episode_meta_\(episode.id.uuidString)")
        WatchAdRangeStore().remove(for: episode.id)
        UserDefaults.standard.removeObject(forKey: "episode_played_\(episode.id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "episode_archived_\(episode.id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "episode_position_\(episode.id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "episode_position_updated_\(episode.id.uuidString)")

        // Remove from podcast episodes list
        var episodeIds = UserDefaults.standard.array(forKey: "podcast_episodes_\(episode.podcastId.uuidString)") as? [String] ?? []
        episodeIds.removeAll { $0 == episode.id.uuidString }
        UserDefaults.standard.set(episodeIds, forKey: "podcast_episodes_\(episode.podcastId.uuidString)")

        // File removal does a directory scan; keep it off the main actor so connectivity
        // callbacks and taps on this same @MainActor object aren't blocked.
        WatchStorageManager.shared.removeFileForEpisodeAsync(id: episode.id) { [weak self] in
            guard let self else { return }
            Log.info("🗑️ DELETE LOCAL EPISODE: episodeId=\(episode.id.uuidString) removal complete")
            self.refreshLocalEpisodes()
        }
    }

    func removeEpisodeFromWatch(_ episode: WatchEpisode) {
        let timestamp = Date().timeIntervalSince1970

        // Gate: reject any in-flight file delivery for this episode that arrives after removal
        markEpisodePendingRemoval(episode.id)
        Log.info("🗑️ REMOVE EPISODE FROM WATCH: episodeId=\(episode.id.uuidString) title='\(episode.title)' pendingRemovalSet=\(isEpisodePendingRemoval(episode.id)) currentFiles=\(localEpisodeFilenames(for: episode.id))")

        if let current = currentEpisode, current.id == episode.id {
            clearLocalSleepTimer(resetSelection: true, restoreVolume: true)
            audioManager.pause()
            currentEpisode = nil
            isPlaying = false
            progress = 0.0
            formattedTime = "0:00"
            duration = 0.0
            clearPresentationStateForLocal()
            updateDisplayTimerIfNeeded()
        }

        deleteLocalEpisode(episode)
        sendEpisodeRemovalRequest(episodeId: episode.id, timestamp: timestamp)
    }

    func sendEpisodeRemovalRequest(episodeId: UUID, timestamp: TimeInterval) {
        let message: [String: Any] = [
            "action": "removeEpisodeFromWatch",
            "episodeId": episodeId.uuidString,
            "timestamp": timestamp
        ]

        Log.info("📤 EPISODE REMOVE REQUEST: episodeId=\(episodeId.uuidString) timestamp=\(timestamp) reachable=\(session?.isReachable ?? false)")

        if let session = session {
            _ = session.transferUserInfo(message)
            if session.isReachable {
                Log.info("📤 SENDING EPISODE REMOVE: Notifying iPhone that episode was removed from Watch")
                session.sendMessage(message, replyHandler: nil) { [weak self] error in
                    Log.error("❌ EPISODE REMOVE SEND FAILED: \(error.localizedDescription)")
                    self?.enqueuePendingMessage(message)
                }
            } else {
                Log.info("📤 ENQUEUED EPISODE REMOVE via transferUserInfo (iPhone unreachable)")
            }
        } else {
            enqueuePendingMessage(message)
        }
    }

    func enqueuePendingMessage(_ message: [String: Any]) {
        var queue = (UserDefaults.standard.array(forKey: pendingConfirmationsKey) as? [[String: Any]]) ?? []
        queue.append(message)
        UserDefaults.standard.set(queue, forKey: pendingConfirmationsKey)
    }

    func flushPendingConfirmations() {
        var queue = (UserDefaults.standard.array(forKey: pendingConfirmationsKey) as? [[String: Any]]) ?? []
        guard !queue.isEmpty, let session = session else { return }

        Log.info("📤 FLUSHING PENDING: \(queue.count) messages via transferUserInfo")
        while !queue.isEmpty {
            let msg = queue.removeFirst()
            _ = session.transferUserInfo(msg)
        }
        UserDefaults.standard.removeObject(forKey: pendingConfirmationsKey)
    }

    // MARK: - Pending ops (e.g., offline bookmark creates)
    func enqueuePendingOp(_ op: [String: Any]) {
        var queue = (UserDefaults.standard.array(forKey: pendingOpsKey) as? [[String: Any]]) ?? []
        queue.append(op)
        UserDefaults.standard.set(queue, forKey: pendingOpsKey)
    }

    /// Hands queued ops (offline bookmarks, played marks, positions) to WatchConnectivity's
    /// durable userInfo queue. The system keeps those across app launches and delivers them
    /// whenever the iPhone is next available, so the local queue can be cleared safely.
    /// (A one-shot sendMessage here used to lose the op when the brief reachability window
    /// closed mid-send, because the queue was cleared regardless.)
    func flushPendingOps() {
        guard let session = session, session.activationState == .activated else { return }
        let queue = (UserDefaults.standard.array(forKey: pendingOpsKey) as? [[String: Any]]) ?? []
        guard !queue.isEmpty else { return }
        let deliverable = Self.pendingOpsToDeliver(queue)
        Log.info("📤 FLUSHING PENDING OPS: \(queue.count) (\(deliverable.count) via transferUserInfo)")
        for msg in deliverable {
            _ = session.transferUserInfo(msg)
        }
        UserDefaults.standard.removeObject(forKey: pendingOpsKey)
    }

    /// Older builds could queue live transport commands (play, seek…); they are stale by the
    /// time the queue flushes, so they are dropped. Everything else is delivered.
    nonisolated static func pendingOpsToDeliver(_ queue: [[String: Any]]) -> [[String: Any]] {
        queue.filter { msg in
            guard let action = msg["action"] as? String else { return true }
            return !liveTransportActions.contains(action)
        }
    }

    func startTransferMonitoring() {
        // Only start if not idle - suspended during idle states
        guard !isAppIdle else {
            Log.info("📊 SETUP: Skipping transfer monitoring - app is idle")
            return
        }
        
        // Monitor much less frequently - reduced from 5.0s to 30.0s
        // Transfer monitoring only needs occasional logging for diagnostics
        transferCheckTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.logOutstandingTransfers()
            }
        }
    }

    func logOutstandingTransfers() {
        guard let session = session else {
            // Only log occasionally to avoid spam - increased from 30s to 60s
            let now = Date()
            if now.timeIntervalSince(lastNoSessionLog) > 60 {
                Log.info("📊 TRANSFER MONITOR: No WCSession available")
                lastNoSessionLog = now
            }
            return
        }

        let outstandingCount = session.outstandingFileTransfers.count
        
        // Only log when transfer count changes or very infrequently for status
        let now = Date()
        let shouldLogStatus = now.timeIntervalSince(lastStatusLog) > 300  // Reduced from 60s to 300s (5 min)
        let countChanged = outstandingCount != lastOutstandingCount
        
        if outstandingCount > 0 && countChanged {
            Log.info("📊 TRANSFER MONITOR: Outstanding transfers changed: \(lastOutstandingCount) -> \(outstandingCount)")
            for (index, transfer) in session.outstandingFileTransfers.enumerated() {
                let metadata = transfer.file.metadata ?? [:]
                let audiobookId = metadata["audiobookId"] as? String ?? "unknown"
                let fileName = transfer.file.fileURL.lastPathComponent
                let progress = transfer.progress.fractionCompleted
                Log.info("   📋 Transfer \(index + 1): \(fileName) - \(audiobookId) (\(String(format: "%.1f%%", progress * 100)))")
            }
            lastStatusLog = now
        } else if shouldLogStatus && outstandingCount == 0 {
            Log.info("📊 TRANSFER MONITOR: No outstanding transfers (periodic status)")
            lastStatusLog = now
        }
        
        lastOutstandingCount = outstandingCount
    }
    
    // MARK: - Idle State Management
    
    func startIdleDetection() {
        Log.info("⏰ SETUP: Starting idle detection monitoring")
        idleDetectionTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkIdleState()
            }
        }
    }
    
    func checkIdleState() {
        let now = Date()
        let timeSinceInteraction = now.timeIntervalSince(lastUserInteractionTime)
        let wasIdle = isAppIdle
        
        // Consider app idle if:
        // 1. No user interaction for idleThreshold time
        // 2. No active playback
        // 3. No active file transfers
        let hasActiveTransfers = (session?.outstandingFileTransfers.count ?? 0) > 0
        let shouldBeIdle = timeSinceInteraction > idleThreshold && 
                          !isPlaying && 
                          !hasActiveTransfers
        
        if shouldBeIdle != wasIdle {
            isAppIdle = shouldBeIdle
            Log.info("⏰ IDLE STATE: App idle state changed to \(shouldBeIdle ? "IDLE" : "ACTIVE")")
            
            if shouldBeIdle {
                suspendNonCriticalTimers()
            } else {
                resumeNonCriticalTimers()
            }
        }
    }
    
    func suspendNonCriticalTimers() {
        Log.info("🛑 TIMERS: Suspending non-critical timers for idle state")
        
        // Crown activity timer no longer needed
        
        storageTimer?.invalidate()
        storageTimer = nil
        
        transferCheckTimer?.invalidate()
        transferCheckTimer = nil

        // Display interpolation timer is unnecessary when idle (not playing)
        displayTimer?.invalidate()
        displayTimer = nil
        
        // Performance monitoring is debug-only overhead
        #if DEBUG
        performanceMonitorTimer?.invalidate()
        performanceMonitorTimer = nil
        #endif
    }
    
    func resumeNonCriticalTimers() {
        let t0 = CFAbsoluteTimeGetCurrent()
        Log.info("▶️ TIMERS: Resuming non-critical timers from idle state")
        Log.playerUI("idleWake resumeNonCriticalTimers start")
        
        // Crown activity monitoring no longer needed
        let tStorage = CFAbsoluteTimeGetCurrent()
        startStorageMonitoring()
        Log.playerUI("idleWake step=startStorageMonitoring elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tStorage))s")

        let tTransfers = CFAbsoluteTimeGetCurrent()
        startTransferMonitoring()
        Log.playerUI("idleWake step=startTransferMonitoring elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tTransfers))s")

        // Only restart display timer if conditions warrant it
        let tDisplay = CFAbsoluteTimeGetCurrent()
        updateDisplayTimerIfNeeded()
        Log.playerUI("idleWake step=updateDisplayTimerIfNeeded elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tDisplay))s")

        // Resume performance monitoring (debug-only)
        #if DEBUG
        let tPerformance = CFAbsoluteTimeGetCurrent()
        if performanceMonitorTimer == nil { startPerformanceMonitoring() }
        Log.playerUI("idleWake step=startPerformanceMonitoring elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tPerformance))s")
        #endif

        Log.playerUI("idleWake resumeNonCriticalTimers complete elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - t0))s")
    }
    
    func recordUserInteraction() {
        let wasIdle = isAppIdle
        let idleDuration = Date().timeIntervalSince(lastUserInteractionTime)
        lastUserInteractionTime = Date()
        Log.playerUI("recordUserInteraction wasIdle=\(wasIdle) idleDuration=\(String(format: "%.1f", idleDuration))s")
        
        // If app was idle, wake it up immediately
        if isAppIdle {
            isAppIdle = false
            resumeNonCriticalTimers()
        }
    }
    
    // MARK: - Performance Monitoring
    
    #if DEBUG
    func startPerformanceMonitoring() {
        Log.info("📈 SETUP: Starting performance monitoring")
        performanceMetrics.reset()
        performanceMonitorTimer = Timer.scheduledTimer(withTimeInterval: performanceLogInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.logPerformanceMetrics()
            }
        }
    }
    
    func logPerformanceMetrics() {
        let uptime = Date().timeIntervalSince(performanceMetrics.startTime)
        let memoryUsage = getMemoryUsage()
        
        // Update counters
        performanceMetrics.userInteractionCount += 1
        
        // Log summary
        Log.info("📈 PERFORMANCE: Uptime: \(String(format: "%.1f", uptime/60))min | Memory: \(String(format: "%.1f", memoryUsage))MB | Idle: \(isAppIdle) | Timers: storage=\(storageTimer != nil), transfer=\(transferCheckTimer != nil), display=\(displayTimer != nil)")
        
        // Reset periodic counters
        performanceMetrics.reset()
    }
    #endif
    
    /// Resolve a human-readable title for a syncing audiobook ID (for diagnostics UI).
    func syncTitle(for audiobookId: UUID) -> String {
        if let t = syncTitleByBook[audiobookId]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        if let current = currentAudiobook, current.id == audiobookId,
           let t = current.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        if let meta = UserDefaults.standard.dictionary(forKey: "local_meta_\(audiobookId.uuidString)"),
           let t = meta["title"] as? String {
            let cleaned = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        return "Audiobook \(audiobookId.uuidString.prefix(8))"
    }

    /// Resolve a human-readable title for a syncing episode ID (for diagnostics UI).
    func syncTitle(for episodeId: UUID, isEpisode: Bool) -> String {
        if let meta = UserDefaults.standard.dictionary(forKey: "local_episode_meta_\(episodeId.uuidString)") {
            let title = meta["title"] as? String ?? ""
            let podcast = meta["podcastTitle"] as? String ?? ""
            let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanedPodcast = podcast.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty && !cleanedPodcast.isEmpty { return "\(cleanedPodcast) – \(cleaned)" }
            if !cleaned.isEmpty { return cleaned }
        }
        return "Episode \(episodeId.uuidString.prefix(8))"
    }

    #if DEBUG
    func getMemoryUsage() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size)/4
        
        let result: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        
        return result == KERN_SUCCESS ? Double(info.resident_size) / (1024 * 1024) : 0.0
    }
    #endif

}

struct PerformanceMetrics {
    var startTime = Date()
    var userInteractionCount = 0
    var timerExecutionCount = 0

    mutating func reset() {
        startTime = Date()
        userInteractionCount = 0
        timerExecutionCount = 0
    }
}
