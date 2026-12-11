import SwiftUI
import WatchConnectivity
import Combine
import Foundation
import CryptoKit
import WatchKit

extension WatchViewModel {
    func setupNotifications() {
        // React to incoming file saves
        NotificationCenter.default.publisher(for: .watchFileReceived)
            .sink { [weak self] notification in
                guard let self = self,
                      let info = notification.userInfo as? [String: Any],
                      let idString = info["audiobookId"] as? String,
                      let current = self.currentAudiobook,
                      current.id.uuidString == idString
                else { return }
                Log.info("⌚ File received for current audiobook. Handling without interrupting playback…")
                // If we have a manifest but current book lacks segments, augment first
                if !current.hasSegments, let segs = self.segmentManifests[current.id], !segs.isEmpty {
                    var dict: [String: Any] = [
                        "id": current.id.uuidString,
                        "title": current.title as Any,
                        "author": current.author as Any,
                        "duration": current.duration,
                        "isCompleted": current.isCompleted
                    ]
                    if let d = current.lastPlayedDate { dict["lastPlayedDate"] = d.timeIntervalSince1970 }
                    if let d = current.dateAdded { dict["dateAdded"] = d.timeIntervalSince1970 }
                    let segDicts: [[String: Any]] = segs.map { s in
                        var segment: [String: Any] = [
                            "id": s.id.uuidString,
                            "segmentIndex": s.segmentIndex,
                            "title": s.title as Any,
                            "startTime": s.startTime,
                            "duration": s.duration,
                            "fileSize": s.fileSize,
                            "isChapterBased": s.isChapterBased,
                            "chapterTitle": s.chapterTitle as Any
                        ]
                        if let checksum = s.checksum, !checksum.isEmpty {
                            segment["checksum"] = checksum
                        }
                        return segment
                    }
                    dict["segments"] = segDicts
                    let updated = WatchAudiobook(from: dict)
                    self.currentAudiobook = updated
                    Task { await self.persistBookAsync(updated) }
                }

                let bookToLoad = self.currentAudiobook ?? current
                let incomingSegmentIndex = (info["segmentIndex"] as? Int)

                // If we're currently playing locally, augment the queue in place when a segment arrives.
                if self.mode == .local, let segIdx = incomingSegmentIndex {
                    if self.audioManager.isPlaybackReady {
                        self.audioManager.ingestNewLocalSegment(segIdx, for: bookToLoad)
                        return
                    }
                    // No player was ever built (e.g. the resume-position segment was still
                    // syncing at load time). Retry the load now that a new segment has
                    // landed, instead of leaving the queue permanently empty.
                    Log.info("⌚ Segment \(segIdx) arrived but no player is loaded yet; retrying load")
                    let startAt = self.lastRemoteTimeByBook[bookToLoad.id]
                    self.audioManager.loadAudiobook(bookToLoad, startAt: startAt)
                    return
                }

                // If remote playback is active, do NOT force switch to local upon background sync; just update UI.
                if self.mode == .remote {
                    Log.info("⌚ Remote mode active; not switching to local on file receipt.")
                    return
                }

                // Only load locally if already in local mode (user has explicitly chosen local)
                // Don't automatically switch from remote/idle to local to prevent race conditions
                if self.mode == .local {
                    Log.info("⌚ Already in local mode; loading audiobook with new segments")
                    let startAt = self.lastRemoteTimeByBook[bookToLoad.id]
                    self.audioManager.loadAudiobook(bookToLoad, startAt: startAt)
                } else {
                    Log.info("⌚ File received but not in local mode; user can manually switch if desired")
                    // Could set UI flag here to indicate local files are available
                }
            }
            .store(in: &cancellables)

        // Storage warnings from delegate
        NotificationCenter.default.publisher(for: .watchStorageWarning)
            .compactMap { $0.userInfo?["message"] as? String }
            .sink { [weak self] msg in self?.storageWarning = msg }
            .store(in: &cancellables)

        // Storage cleanup evicted tracked audiobook/episode files — tell the phone immediately
        // rather than waiting for the next reachable reconcile pass.
        NotificationCenter.default.publisher(for: .watchFilesEvicted)
            .compactMap { $0.userInfo?["evicted"] as? [WatchStorageManager.EvictedFile] }
            .sink { [weak self] evicted in
                guard let self else { return }
                for file in evicted {
                    switch file.kind {
                    case .audiobook(let segmentIndex):
                        Log.info("⌚ Notifying iPhone of evicted audiobook file: \(file.id.uuidString) segment=\(segmentIndex.map(String.init) ?? "nil")")
                        self.sendFileEvictedNotification(audiobookId: file.id, segmentIndex: segmentIndex)
                    case .episode:
                        Log.info("⌚ Notifying iPhone of evicted episode file: \(file.id.uuidString)")
                        self.sendEpisodeEvictedNotification(episodeId: file.id)
                    }
                }
            }
            .store(in: &cancellables)
    }

    @MainActor
    func handleMessage(_ message: [String: Any]) {
        // Immediate processing of critical messages
        let action = message["action"] as? String ?? "unknown"
        let hasPlaybackSnapshot = (message["playback"] as? [String: Any]) != nil

        // Handled before throttling, which can drop superseded messages.
        if action == "playbackSpeeds" {
            audioManager.mergePlaybackSpeeds(message["speeds"] as? [[String: Any]] ?? [])
            return
        }
        
        // Ad ranges for downloaded episodes (PP-3): a small full map from the phone. Older phones never send it.
        if action == AdRangeWire.updateAction {
            handleAdRangesUpdate(message)
            return
        }

        // For playback control responses, process immediately but lightly
        if ["play", "pause", "playPause", "skipForward", "skipBackward", "seek"].contains(action) || hasPlaybackSnapshot {
            handleLightweightMessage(message)
            return
        }
        
        // For heavy messages (audiobook data, status updates), throttle and process async
        throttleAndProcessMessage(message)
    }
    
    /// Stores the phone's ad ranges for episodes on this Watch and tells the player about the one
    /// that is loaded. A malformed message changes nothing.
    @MainActor
    func handleAdRangesUpdate(_ message: [String: Any], store: WatchAdRangeStore = WatchAdRangeStore()) {
        guard let update = AdRangeWire.decodeUpdate(message) else {
            Log.info("⌚ adRangesUpdate ignored: missing timestamp")
            return
        }
        let changed = store.apply(update)
        Log.info("⌚ adRangesUpdate: \(update.entries.count) episodes with ranges, \(changed.count) changed")
        if !changed.isEmpty { audioManager.adRangesDidChange(for: changed) }
    }

    /// When the phone wrote a position: the first `sentAt` (or `timestamp`) found in the
    /// given payloads, in order. nil when the phone didn't stamp it (older builds).
    nonisolated static func remoteAuthoredAt(_ payloads: [String: Any]...) -> Double? {
        for payload in payloads {
            for key in ["sentAt", "timestamp"] {
                if let value = payload[key] as? Double, value > 0 { return value }
                if let value = payload[key] as? NSNumber, value.doubleValue > 0 { return value.doubleValue }
            }
        }
        return nil
    }

    func handleLightweightMessage(_ message: [String: Any]) {
        let action = message["action"] as? String ?? "unknown"
        Log.info("⌚ Received (lightweight): \(action) keys: \(Array(message.keys)) | currentMode: \(mode)")
        let playbackSnapshot = (message["playback"] as? [String: Any]) ?? message

        considerAutoSwitchingToRemote(from: playbackSnapshot)
        applySyncedPreferencesAndRefreshIfNeeded(from: playbackSnapshot)

        // Only process essential playback state for immediate UI updates
        if mode == .remote {
            updateRemoteContentMetadata(from: playbackSnapshot)

            if let isPlaying = boolValue(from: playbackSnapshot["isPlaying"]),
               shouldApplyRemoteIsPlaying(isPlaying, source: "lightweight:\(action)") {
                self.isPlaying = isPlaying
                self.anchorIsPlaying = isPlaying
                updateRemotePresentationState(isPlaying: isPlaying)
            }

            if let currentTime = doubleValue(from: playbackSnapshot["currentTime"]) {
                let now = Date()
                self.anchorTime = currentTime
                self.anchorDate = now
                self.lastRemoteTime = currentTime
                self.lastRemoteUpdateAt = now

                if let id = currentAudiobook?.id {
                    self.lastRemoteTimeByBook[id] = currentTime
                    // Stamp with when the phone sent it, so a late snapshot can't
                    // overwrite a newer position (arrival time made it look newest).
                    throttledPersistRemotePosition(
                        currentTime, for: id,
                        authoredAt: Self.remoteAuthoredAt(playbackSnapshot, message)
                    )
                }
            } else {
                self.anchorDate = Date()
            }

            if let playbackRate = floatValue(from: playbackSnapshot["playbackRate"]) {
                if self.playbackRate != playbackRate { self.playbackRate = playbackRate }
                self.anchorRate = Double(playbackRate)
            }

            if let duration = doubleValue(from: playbackSnapshot["duration"]) {
                if self.duration != duration { self.duration = duration }
            }

            if let chapterIndex = intValue(from: playbackSnapshot["currentChapterIndex"]) {
                self.setChapterIndex(chapterIndex)
            }

            updateDisplayTimerIfNeeded()
        }
    }

    func updateRemoteContentMetadata(from message: [String: Any]) {
        guard mode == .remote else { return }
        guard let rawType = message["contentType"] as? String else { return }

        let contentType = rawType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !contentType.isEmpty else { return }

        if contentType != "audiobook" {
            // When the iPhone shuts down it sends a "nothing playing" context with
            // t=0 and a non-audiobook contentType.  Preserve the current audiobook
            // so the watch can still show what was last playing and let the user
            // resume from the watch.  Only clear if a genuinely different content
            // type (e.g. podcastEpisode) is actively playing.
            let isShutdownMessage = (message["currentTime"] as? Double ?? 0) == 0
                && message["isPlaying"] as? Bool != true
                && (message["contentTitle"] as? String)?.isEmpty != false
            if !isShutdownMessage {
                remoteContentType = contentType
                remoteContentID = (message["contentId"] as? String).flatMap(UUID.init(uuidString:))
                if let rawTitle = message["contentTitle"] as? String {
                    let cleanedTitle = sanitizeTitle(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
                    remoteContentTitle = cleanedTitle.isEmpty ? nil : cleanedTitle
                } else {
                    remoteContentTitle = nil
                }
                if let rawSubtitle = message["contentSubtitle"] as? String {
                    let cleanedSubtitle = rawSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    remoteContentSubtitle = cleanedSubtitle.isEmpty ? nil : cleanedSubtitle
                } else {
                    remoteContentSubtitle = nil
                }
                if currentAudiobook != nil {
                    Log.info("⌚ Clearing stale audiobook context for remote contentType=\(contentType)")
                }
                currentAudiobook = nil
                currentChapterIndex = 0
            } else {
                Log.info("⌚ Preserving audiobook context despite non-audiobook tick (likely iPhone shutdown)")
                if (remoteContentType == nil || remoteContentType == "none"), let currentAudiobook {
                    remoteContentType = "audiobook"
                    remoteContentID = currentAudiobook.id
                    remoteContentTitle = currentAudiobook.title
                    remoteContentSubtitle = currentAudiobook.author
                }
            }
            return
        }

        remoteContentType = contentType
        remoteContentID = (message["contentId"] as? String).flatMap(UUID.init(uuidString:))

        if let rawTitle = message["contentTitle"] as? String {
            let cleanedTitle = sanitizeTitle(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
            remoteContentTitle = cleanedTitle.isEmpty ? nil : cleanedTitle
        }

        if let rawSubtitle = message["contentSubtitle"] as? String {
            let cleanedSubtitle = rawSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
            remoteContentSubtitle = cleanedSubtitle.isEmpty ? nil : cleanedSubtitle
        }
    }

    func boolValue(from value: Any?) -> Bool? {
        switch value {
        case let bool as Bool:
            return bool
        case let number as NSNumber:
            return number.boolValue
        default:
            return nil
        }
    }

    func doubleValue(from value: Any?) -> Double? {
        switch value {
        case let double as Double:
            return double
        case let float as Float:
            return Double(float)
        case let int as Int:
            return Double(int)
        case let number as NSNumber:
            return number.doubleValue
        default:
            return nil
        }
    }

    func floatValue(from value: Any?) -> Float? {
        switch value {
        case let float as Float:
            return float
        case let double as Double:
            return Float(double)
        case let number as NSNumber:
            return number.floatValue
        default:
            return nil
        }
    }

    func intValue(from value: Any?) -> Int? {
        switch value {
        case let int as Int:
            return int
        case let int32 as Int32:
            return Int(int32)
        case let int64 as Int64:
            return Int(int64)
        case let number as NSNumber:
            return number.intValue
        default:
            return nil
        }
    }

    func clampUnit(_ value: Double) -> Double {
        max(0.0, min(1.0, value))
    }

    func throttleAndProcessMessage(_ message: [String: Any]) {
        // Cancel any pending processing — Task cancellation is cooperative and reliable,
        // unlike DispatchWorkItem which cannot cancel a Task already spawned inside it.
        messageProcessingTask?.cancel()

        let now = Date()
        let timeSinceLastProcess = now.timeIntervalSince(lastMessageProcessTime)

        // Throttle to max 2 message processing per second
        let throttleDelay = max(0, 0.5 - timeSinceLastProcess)

        messageProcessingTask = Task { @MainActor [weak self] in
            if throttleDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(throttleDelay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            self.lastMessageProcessTime = Date()
            self.processMessageAsync(message)
        }
    }
    
    @MainActor
    func processMessageAsync(_ message: [String: Any]) {
        // Route by lane if present, otherwise use legacy processing
        if let laneString = message["lane"] as? String, let lane = SyncLane(rawValue: laneString) {
            processLaneMessage(lane, message: message)
        } else {
            processLegacyMessage(message)
        }
    }
    
    func processLaneMessage(_ lane: SyncLane, message: [String: Any]) {
        let suppressTickLogsInLocalMode = (lane == .playbackTick && mode != .remote)
        if !suppressTickLogsInLocalMode {
            Log.info("⌚ Processing \(lane.rawValue) lane: keys=\(Array(message.keys)) | mode=\(mode)")
        }

        applyEpochIfNeeded(from: message)
        
        // Sequence validation with gap detection
        if let seq = message["seq"] as? Int64 {
            let lastSeq = laneSequences[lane] ?? 0
            if seq <= lastSeq {
                laneMetrics[lane, default: WatchLaneMetrics()].recordDuplicate()
                Log.info("⌚ Dropping out-of-order \(lane.rawValue) message seq=\(seq) (last=\(lastSeq))")
                return
            }
            
            // Detect sequence gaps (missing messages)
            if seq > lastSeq + 1 {
                let gap = seq - lastSeq - 1
                laneMetrics[lane, default: WatchLaneMetrics()].recordGap(gap)
                if !suppressTickLogsInLocalMode {
                    Log.info("⌚ Detected \(gap) missing \(lane.rawValue) messages (\(lastSeq + 1) to \(seq - 1))")
                }
                
                // For critical gaps in tick lane, request status
                if lane == .playbackTick && gap > 3 && mode == .remote {
                    Log.info("⌚ Large tick gap detected - requesting status recovery")
                    requestiPhoneStatusWithValidation(force: false, origin: .automatic)
                }
            }
            
            laneSequences[lane] = seq
        }
        
        laneMetrics[lane, default: WatchLaneMetrics()].recordReceived()
        
        let now = Date().timeIntervalSince1970
        lastLaneProcessedAt[lane] = now
        
        switch lane {
        case .playbackTick:
            processTickMessage(message)
        case .changeEvent:
            processChangeMessage(message)
        case .metadataSnapshot:
            processSnapshotMessage(message)
        }
    }

    @discardableResult
    func applySyncedPreferences(from message: [String: Any], defaults: UserDefaults = .standard) -> Bool {
        if let forward = message["skipForwardInterval"] as? Double {
            skipForwardInterval = forward
        } else if let forward = message["skipForwardInterval"] as? NSNumber {
            skipForwardInterval = forward.doubleValue
        }

        if let backward = message["skipBackwardInterval"] as? Double {
            skipBackwardInterval = backward
        } else if let backward = message["skipBackwardInterval"] as? NSNumber {
            skipBackwardInterval = backward.doubleValue
        }

        var maxSyncSpaceMB: Int?
        if let raw = message["watchMaxSyncSpaceMB"] as? Int {
            maxSyncSpaceMB = raw
        } else if let raw = message["watchMaxSyncSpaceMB"] as? NSNumber {
            maxSyncSpaceMB = raw.intValue
        }
        if let maxSyncSpaceMB {
            let didUpdate = WatchStorageManager.shared.updateMaxSyncSpaceMB(maxSyncSpaceMB)
            if didUpdate {
                Log.info("💾 Applied watch sync max from iPhone: \(WatchStorageManager.shared.currentMaxSyncSpaceMB())MB")
                updateStorageInfo()
            }
        }

        // Resume-rewind prefs synced from iPhone
        if let enabled = message["resumeRewindEnabled"] as? Bool {
            resumeRewindEnabled = enabled
        }
        if let threshold = message["resumeRewindThreshold"] as? Double, threshold > 0 {
            longPauseThreshold = threshold
        } else if let threshold = message["resumeRewindThreshold"] as? NSNumber, threshold.doubleValue > 0 {
            longPauseThreshold = threshold.doubleValue
        }
        if let amount = message["resumeRewindAmount"] as? Double, amount > 0 {
            rewindAmount = amount
        } else if let amount = message["resumeRewindAmount"] as? NSNumber, amount.doubleValue > 0 {
            rewindAmount = amount.doubleValue
        }

        guard let rawAccent = message["accentColor"] as? String,
              AccentColorOption(rawValue: rawAccent) != nil else {
            return false
        }

        let existingAccent = defaults.string(forKey: AppPreferenceKey.accentColor)
        guard existingAccent != rawAccent else {
            return false
        }

        defaults.set(rawAccent, forKey: AppPreferenceKey.accentColor)
        Log.info("🎨 Applied mirrored watch accent from iPhone: \(rawAccent)")
        return true
    }

    func applySyncedPreferencesAndRefreshIfNeeded(from message: [String: Any]) {
        if applySyncedPreferences(from: message) {
            ComplicationController.reloadAllComplications()
        }
    }
    
    func processTickMessage(_ message: [String: Any]) {
        considerAutoSwitchingToRemote(from: message)
        applySyncedPreferencesAndRefreshIfNeeded(from: message)

        guard mode == .remote else {
            if !hasLoggedLocalTickSuppression {
                Log.debug("⌚ Ignoring playback tick lane while in local mode")
                hasLoggedLocalTickSuppression = true
            }
            return
        }

        if hasLoggedLocalTickSuppression {
            hasLoggedLocalTickSuppression = false
        }

        updateRemoteContentMetadata(from: message)

        let tickIsPlaying = message["isPlaying"] as? Bool
        let applyTickIsPlaying = tickIsPlaying.map { shouldApplyRemoteIsPlaying($0, source: "tick") } ?? false

        // Update anchor from tick data
        if let currentTime = message["currentTime"] as? Double {
            let now = Date()
            anchorTime = currentTime
            anchorDate = now
            if applyTickIsPlaying || tickIsPlaying == nil {
                anchorIsPlaying = tickIsPlaying ?? false
            }
            anchorRate = Double(message["playbackRate"] as? Float ?? 1.0)

            lastRemoteTime = currentTime
            lastRemoteUpdateAt = now

            // Persist position using contentId/contentType directly from the message.
            // Do NOT rely on currentAudiobook being set — it's nil for all episode ticks
            // and for audiobook ticks before the first heavyweight snapshot arrives.
            if let idString = message["contentId"] as? String, let id = UUID(uuidString: idString) {
                let contentType = message["contentType"] as? String ?? ""
                let authoredAt = message["sentAt"] as? Double
                if contentType == "audiobook" {
                    lastRemoteTimeByBook[id] = currentTime
                    throttledPersistRemotePosition(currentTime, for: id, authoredAt: authoredAt)
                } else if contentType == "podcastEpisode" {
                    persistRemoteEpisodePositionIfLocal(currentTime, for: id, authoredAt: authoredAt)
                }
            }
        }
        
        // Update UI state
        if let isPlaying = tickIsPlaying, applyTickIsPlaying {
            self.isPlaying = isPlaying
            updateRemotePresentationState(isPlaying: isPlaying)
        }
        if let playbackRate = message["playbackRate"] as? Float {
            self.playbackRate = playbackRate
        }
        if let duration = message["duration"] as? Double {
            if self.duration != duration { self.duration = duration }
        }
        if let chapterIndex = message["currentChapterIndex"] as? Int {
            self.setChapterIndex(chapterIndex)
        }
        updateDisplayTimerIfNeeded()
        
        Log.info("⌚ Tick processed: t=\(message["currentTime"] as? Double ?? 0), playing=\(isPlaying)")
    }
    
    func processChangeMessage(_ message: [String: Any]) {
        // Handle authoritative library list — prune stale local files then return.
        if message["action"] as? String == "authoritativeLibrary" {
            let cl = message["continueListening"] as? [[String: Any]] ?? []
            let od = message["onDeck"] as? [[String: Any]] ?? []
            let pl = message["playlists"] as? [[String: Any]] ?? []
            let syncedContent = message["syncedContent"] as? [String: Any]
            let hasSyncedContentKey = syncedContent != nil
            let syncedAudiobookIds = syncedContent?["audiobookIds"] as? [String] ?? []
            let syncedEpisodeIds = syncedContent?["episodeIds"] as? [String] ?? []
            Log.info("⌚ Received authoritative library: \(cl.count) CL + \(od.count) OnDeck + \(pl.count) playlists + \(syncedAudiobookIds.count + syncedEpisodeIds.count) synced")
            pruneStaleLocalFiles(
                continueListening: cl,
                onDeck: od,
                playlists: pl,
                syncedAudiobookIds: syncedAudiobookIds,
                syncedEpisodeIds: syncedEpisodeIds,
                payloadIncludesSyncedContent: hasSyncedContentKey
            )
            storeIPhoneContinueListening(cl)
            storeIPhoneOnDeck(od)
            storePlaylists(pl)
            refreshLocalEpisodes()
            return
        }

        Log.info("⌚ Processing change event")

        updateRemoteContentMetadata(from: message)
        applySyncedPreferencesAndRefreshIfNeeded(from: message)
        
        // Update anchor if timing data present
        if let currentTime = message["currentTime"] as? Double {
            let now = Date()
            anchorTime = currentTime
            anchorDate = now
            anchorIsPlaying = message["isPlaying"] as? Bool ?? anchorIsPlaying
            
            lastRemoteTime = currentTime
            lastRemoteUpdateAt = now
        }
        
        // Apply changes
        if let playbackRate = message["playbackRate"] as? Float {
            self.playbackRate = playbackRate
            anchorRate = Double(playbackRate)
            Log.info("⌚ Rate changed to \(playbackRate)x")
        }
        
        if mode != .local, let sleepActive = message["sleepTimerActive"] as? Bool {
            self.sleepTimerActive = sleepActive
            Log.info("⌚ Sleep timer: \(sleepActive)")
        }
        
        if mode != .local, let sleepRemaining = message["sleepTimerRemaining"] as? Double {
            self.sleepTimerRemaining = sleepRemaining
        }
        
        if let seekTime = message["seekTime"] as? Double {
            // For seeks, snap displayedTime immediately
            displayedTime = seekTime
            anchorTime = seekTime
            anchorDate = Date()
            Log.info("⌚ Seek to \(seekTime)s")
        }

    }
    
    func processSnapshotMessage(_ message: [String: Any]) {
        Log.info("⌚ Processing metadata snapshot (deferred)")
        
        // Process heavy audiobook parsing in background
        if let audiobookData = message["audiobook"] as? [String: Any] {
            Task.detached { [weak self] in
                let incoming = WatchAudiobook(from: audiobookData)

                // Defer to avoid blocking time-sensitive updates
                try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
                
                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    self.processAudiobookUpdate(incoming, from: message)
                }
            }
        }
    }
    
    func processLegacyMessage(_ message: [String: Any]) {
        let action = message["action"] as? String ?? "unknown"

        applySyncedPreferencesAndRefreshIfNeeded(from: message)

        // Reduce logging for high-frequency progress updates
        let isProgressUpdate = action == "segmentProgress"
        if !isProgressUpdate {
            Log.info("⌚ Processing legacy: \(action) keys: \(Array(message.keys)) | currentMode: \(mode)")
        }

        applyEpochIfNeeded(from: message)
        updateRemoteContentMetadata(from: message)

        // Check if this message is stale relative to the last user action
        // This protects optimistic UI updates from being overwritten by old status messages
        // But be more lenient for important messages like audiobook data and sync updates
        if action == "playbackStatus" || action == "timeUpdate" {
            if let sentAtInterval = message["sentAt"] as? Double {
                let sentAtDate = Date(timeIntervalSince1970: sentAtInterval)
                let timeSinceUserAction = sentAtDate.timeIntervalSince(lastUserActionDate)
                
                // Only ignore messages that are significantly older (more than 2 seconds)
                // This prevents legitimate delayed responses from being dropped
                if timeSinceUserAction < -2.0 {
                    Log.info("⌚ Ignoring stale message sent \(String(format: "%.1f", -timeSinceUserAction))s before last action")
                    return
                }
            }
        }

        // More selective sequence number handling
        if let seq = (message["seq"] as? Int64) ?? (message["seq"] as? NSNumber)?.int64Value {
            // Allow some tolerance for out-of-order messages, especially for different message types
            let seqDiff = seq - lastRemoteSeq

            if seqDiff <= 0 {
                // For critical sync messages, be more lenient with sequence numbers
                let isCriticalMessage = [
                    "transferQueued", "transferStarted", "transferProgress",
                    "transferCompleted", "transferFinished", "transferError",
                    "transferFailed", "segmentManifest", "audiobook"
                ].contains(action)

                if isCriticalMessage && seqDiff >= -2 {
                    Log.info("⌚ Accepting slightly out-of-order critical message seq=\(seq) (last=\(lastRemoteSeq))")
                } else {
                    Log.info("⌚ Dropping non-incrementing message seq=\(seq) (last=\(lastRemoteSeq)) for action=\(action)")
                    return
                }
            }

            // Update sequence number for future comparisons
            if seq > lastRemoteSeq {
                lastRemoteSeq = seq
            }
        }
        
        // Process playback/time anchors BEFORE heavy audiobook data to reduce jitter
        // (heavy parsing runs in background after anchors are updated)
        
        // Defer audiobook processing slightly to let time anchors settle
        if let audiobookData = message["audiobook"] as? [String: Any] {
            Log.info("⌚ Processing audiobook keys: \(Array(audiobookData.keys)) (deferred)")
            
            Task.detached { [weak self] in
                let incoming = WatchAudiobook(from: audiobookData)

                // Small delay to avoid fighting with immediate time/UI updates
                try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
                
                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    self.processAudiobookUpdate(incoming, from: message)
                }
            }
        } else if action == "playbackStatus" {
            Log.info("⌚ Received playbackStatus without audiobook data")
        }

        // Handle delete requests from iPhone (processed immediately, before throttle logic)
        if action == "deleteAudiobook" {
            if let idString = message["audiobookId"] as? String, let id = UUID(uuidString: idString) {
                Log.info("⌚ Received delete request for audiobook: \(idString)")
                // If currently playing this audiobook, stop playback before deletion
                if let current = currentAudiobook, current.id == id {
                    audioManager.pause()
                    currentAudiobook = nil
                }
                deleteLocalAudiobook(id: id)
            } else {
                Log.info("⌚ Delete request missing or invalid audiobookId")
            }
        }

        if action == "deleteEpisodeFromWatch" {
            if let idString = message["episodeId"] as? String, let episodeId = UUID(uuidString: idString) {
                Log.info("⌚ Received deleteEpisodeFromWatch from iPhone: \(idString)")
                markEpisodePendingRemoval(episodeId)
                if let episode = loadLocalEpisodes().first(where: { $0.id == episodeId }) {
                    // Stop playback if this episode is currently playing
                    if let current = currentEpisode, current.id == episodeId {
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
                    refreshLocalEpisodes()
                } else {
                    // File may already be absent — ensure any remnant is cleaned up
                    WatchStorageManager.shared.removeFileForEpisodeAsync(id: episodeId)
                    clearEpisodePendingRemoval(episodeId)
                }
            } else {
                Log.info("⌚ deleteEpisodeFromWatch: missing or invalid episodeId")
            }
        }

        // Enhanced transfer progress handling
        switch action {
        case "transferQueued", "transferStarted":
            handleTransferQueued(message)
        case "transferProgress":
            handleTransferProgress(message)
        case "transferCompleted", "transferFinished":
            handleTransferFinished(message)
        case "transferError", "transferFailed":
            handleTransferError(message)
        case "segmentManifest":
            handleSegmentManifest(message)
        case "episodeTransferQueued":
            handleEpisodeTransferQueued(message)
        case "episodeTransferProgress":
            handleEpisodeTransferProgress(message)
        default:
            break
        }

        // Transfer/sync bookkeeping carries a download "progress" fraction, not playback
        // state. Letting it fall through moved the remote progress bar to the download %.
        if Self.isTransferBookkeepingAction(action) {
            return
        }

        considerAutoSwitchingToRemote(from: message)

        // Process playback state (only when mirroring remote)
        if !isProgressUpdate {
            Log.info("⌚ Processing playback state - mode: \(mode), will process: \(mode == .remote)")
        }

        // Handle coordination between iPhone and Watch playback
        if mode == .local {
            // If Watch is in local mode but iPhone starts playing, pause local Watch playback
            if let iPhoneIsPlaying = message["isPlaying"] as? Bool, iPhoneIsPlaying && audioManager.isPlaying {
                Log.info("⌚ iPhone started playback while Watch was playing locally. Pausing Watch to avoid conflict.")
                audioManager.pause()
                // Clear Watch's Now Playing info to allow iPhone to take control
                WatchMediaPlayerManager.shared.clearNowPlayingInfo()
            }
        } else if mode == .remote {
            // Process playback state
            if let isPlaying = message["isPlaying"] as? Bool,
               shouldApplyRemoteIsPlaying(isPlaying, source: "legacy:\(action)") {
                Log.info("⌚ isPlaying: \(self.isPlaying) → \(isPlaying)")
                self.isPlaying = isPlaying
                updateRemotePresentationState(isPlaying: isPlaying)
                let now = Date()
                
                // Only adjust anchors on meaningful state transitions
                if isPlaying != self.anchorIsPlaying {
                    if !isPlaying {
                        // Pausing: freeze anchor at current displayed time so UI locks precisely
                        self.anchorTime = self.displayedTime
                        self.anchorDate = now
                    }
                    // Resuming: do not modify anchors here; wait for a time packet
                    self.anchorIsPlaying = isPlaying
                }
                
            }

            if let progress = message["progress"] as? Double {
                // Only log significant progress changes (>10%) to reduce spam
                if !isProgressUpdate || abs(progress - self.progress) >= 0.1 {
                    Log.info("⌚ progress: \(String(format: "%.2f", self.progress)) → \(String(format: "%.2f", progress))")
                }
                self.progress = progress
            }
            
            if let duration = message["duration"] as? Double {
                Log.info("⌚ duration: \(String(format: "%.1f", self.duration)) → \(String(format: "%.1f", duration))")
                if self.duration != duration { self.duration = duration }
            }

            if let currentTime = message["currentTime"] as? Double {
                // CRITICAL FIX: Use message ARRIVAL time instead of sentAt for anchor
                // Using sentAt (when message was sent) causes backward interpolation due to network latency
                // Using arrival time (now) means we always interpolate forward from current moment
                let now = Date()

                anchorTime = currentTime
                anchorDate = now  // Use NOW (arrival time), not sentAt!
                anchorIsPlaying = self.isPlaying
                if let r = message["playbackRate"] as? Double {
                    anchorRate = r
                } else if let r = message["playbackRate"] as? Float {
                    anchorRate = Double(r)
                } else {
                    anchorRate = Double(self.playbackRate)
                }

                // Do not snap UI to raw packet time here; let timer interpolate.
                lastRemoteTime = currentTime
                lastRemoteUpdateAt = now

                // Persist position using contentId/contentType directly from the message.
                // Do NOT rely on currentAudiobook being set — it's nil for all episode ticks
                // and for audiobook ticks before the first heavyweight snapshot arrives.
                if let idString = message["contentId"] as? String, let id = UUID(uuidString: idString) {
                    let contentType = message["contentType"] as? String ?? ""
                    let authoredAt = Self.remoteAuthoredAt(message)
                    if contentType == "audiobook" {
                        lastRemoteTimeByBook[id] = currentTime
                        throttledPersistRemotePosition(currentTime, for: id, authoredAt: authoredAt)
                    } else if contentType == "podcastEpisode" {
                        persistRemoteEpisodePositionIfLocal(currentTime, for: id, authoredAt: authoredAt)
                    }
                }
            }
            
            if let playbackRate = message["playbackRate"] as? Float {
                Log.info("⌚ rate: \(self.playbackRate) → \(playbackRate)")
                self.playbackRate = playbackRate
                // Update anchor rate to keep interpolation consistent
                anchorRate = Double(playbackRate)
            }
            if mode != .local, let sleepActive = message["sleepTimerActive"] as? Bool {
                self.sleepTimerActive = sleepActive
            }
            if mode != .local, let sleepRemain = message["sleepTimerRemaining"] as? Double {
                self.sleepTimerRemaining = sleepRemain
            }
            
            if let chapterIndex = message["currentChapterIndex"] as? Int {
                Log.info("⌚ chapterIndex: \(self.currentChapterIndex) → \(chapterIndex)")
                #if DEBUG
                print("⌚ DEBUG: currentChapterIndex sync from iPhone: \(self.currentChapterIndex) → \(chapterIndex)")
                #endif
                self.setChapterIndex(chapterIndex)
            }
            
            if !isProgressUpdate {
                Log.info("⌚ Message processed (playing=\(isPlaying) progress=\(String(format: "%.2f", progress)))")
            }

            updateDisplayTimerIfNeeded()
        } else {
            if !isProgressUpdate {
                Log.info("⌚ Skipping playback updates - not in remote mode")
            }
        }
        
    }

    func considerAutoSwitchingToRemote(from message: [String: Any]) {
        let remoteIsPlaying: Bool
        if let explicit = message["isPlaying"] as? Bool {
            remoteIsPlaying = explicit
        } else if let state = message["state"] as? String {
            remoteIsPlaying = state.lowercased() == "playing"
        } else {
            remoteIsPlaying = false
        }

        if autoRemoteSuppressed,
           let expiry = autoRemoteSuppressedExpiry,
           Date() >= expiry {
            autoRemoteSuppressed = false
            autoRemoteSuppressedExpiry = nil
        }

        if !remoteIsPlaying {
            // Remote playback paused/stopped – allow future auto-switches once user isn't playing locally.
            if !audioManager.isPlaying {
                autoRemoteSuppressed = false
                autoRemoteSuppressedExpiry = nil
            }
            return
        }

        if pendingInitialProgressReconciliation && mode == .local && audioManager.isPlaying {
            Log.info("⌚ Auto-remote suppressed: local playback reconciling on launch")
            return
        }

        pendingInitialProgressReconciliation = false

        guard !autoRemoteSuppressed else {
            Log.info("⌚ Auto-remote suppressed: user chose local mode during active iPhone playback")
            return
        }

        // Avoid interrupting active local playback when user explicitly chose watch mode.
        if mode == .local && audioManager.isPlaying {
            Log.info("⌚ Auto-remote suppressed: local playback active")
            return
        }

        if mode != .remote {
            Log.info("⌚ Auto-switching to remote mode due to active iPhone playback")
            setMode(.remote)
        }

    }

    func handleSegmentManifest(_ message: [String: Any]) {
        guard let idString = message["audiobookId"] as? String,
              let bookId = UUID(uuidString: idString) else { return }

        // Parse segments array; convert key "index" -> "segmentIndex" expected by WatchAudioSegment
        var parsed: [WatchAudioSegment] = []
        if let segmentsArray = message["segments"] as? [[String: Any]] {
            for var d in segmentsArray {
                if d["segmentIndex"] == nil, let idx = d["index"] { d["segmentIndex"] = idx }
                parsed.append(WatchAudioSegment(from: d))
            }
        }

        segmentManifests[bookId] = parsed
        pruneSegmentManifestCache(keeping: Set([bookId]))

        // Persist segment metadata for offline reconstruction
        WatchPersistenceManager.shared.mergeSegments(parsed, for: bookId)

        // If this is the current book, adopt the incoming segments whenever they differ from
        // what it already holds. The book having segments is no reason to keep them: a
        // re-split leaves `currentAudiobook` carrying dead segment IDs, and validating
        // against those is exactly what makes a fully-synced book report 0 playable
        // segments. The manifest the phone just sent is the authority.
        if let current = currentAudiobook,
           current.id == bookId,
           !parsed.isEmpty,
           current.segments.map(\.id) != parsed.map(\.id) {
            // Rebuild audiobook dictionary preserving fields, adding segments
            var dict: [String: Any] = [
                "id": current.id.uuidString,
                "title": current.title as Any,
                "author": current.author as Any,
                "duration": current.duration,
                "isCompleted": current.isCompleted
            ]
            if let d = current.lastPlayedDate { dict["lastPlayedDate"] = d.timeIntervalSince1970 }
            if let d = current.dateAdded { dict["dateAdded"] = d.timeIntervalSince1970 }
            // chapters, bookmarks not persisted here; they are optional
            let segDicts: [[String: Any]] = parsed.map { s in
                var segment: [String: Any] = [
                    "id": s.id.uuidString,
                    "segmentIndex": s.segmentIndex,
                    "title": s.title as Any,
                    "startTime": s.startTime,
                    "duration": s.duration,
                    "fileSize": s.fileSize,
                    "isChapterBased": s.isChapterBased,
                    "chapterTitle": s.chapterTitle as Any
                ]
                if let checksum = s.checksum, !checksum.isEmpty {
                    segment["checksum"] = checksum
                }
                return segment
            }
            dict["segments"] = segDicts
            let updated = WatchAudiobook(from: dict)
            currentAudiobook = updated
            Task { await persistBookAsync(updated) }
            // Enforce segments-only policy: purge any legacy monolithic file to free space
            WatchStorageManager.shared.removeMonolithicFileForAudiobookAsync(id: bookId)
        }

        // Re-check what the on-disk files look like under the new manifest, then retry
        // playback. Runs after `currentAudiobook` has been refreshed above so the reload
        // validates against the incoming segments rather than the ones it just replaced.
        if !parsed.isEmpty {
            WatchStorageManager.shared.reconcileSegmentFiles(for: bookId, expectedSegments: parsed) { [weak self] _, _ in
                guard let self else { return }
                NotificationCenter.default.post(name: .watchSyncStatusChanged, object: nil)
                if let book = self.currentAudiobook,
                   book.id == bookId,
                   self.mode == .local,
                   !self.audioManager.isPlaybackReady {
                    let startAt = self.lastRemoteTimeByBook[bookId]
                    self.audioManager.loadAudiobook(book, startAt: startAt)
                }
            }
        }
    }

    func pruneSegmentManifestCache(keeping additionalIDs: Set<UUID> = []) {
        var retainIds = additionalIDs
        if let currentBookId = currentAudiobook?.id {
            retainIds.insert(currentBookId)
        }
        retainIds.formUnion(syncingBookIds)

        guard !retainIds.isEmpty else {
            if !segmentManifests.isEmpty {
                segmentManifests.removeAll()
            }
            return
        }

        segmentManifests = segmentManifests.filter { retainIds.contains($0.key) }
    }


    // MARK: - Remote display interpolation
    func startDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                guard self.mode == .remote, self.duration > 0 else { return }
                // Use anchor + elapsed to estimate display time between packets
                let now = Date()
                var t = self.anchorTime
                if self.anchorIsPlaying {
                    t += now.timeIntervalSince(self.anchorDate) * self.anchorRate
                }
                t = max(0, min(self.duration, t))

                // If paused, lock to anchor precisely
                if !self.anchorIsPlaying {
                    self.displayedTime = t
                } else {
                    // Always move forward monotonically; never regress for routine packets
                    // Only snap backward when the phone reports a clear backwards seek
                    let drift = t - self.displayedTime
                    if drift < -2.0 {
                        self.displayedTime = t
                    } else if drift > 2.0 {
                        // Large forward correction (e.g., missed packets) — jump ahead smoothly
                        self.displayedTime = t
                    } else {
                        self.displayedTime = max(self.displayedTime, t)
                    }
                }

                self.formattedTime = self.formatTime(self.displayedTime)
                guard self.duration > 0 else { return }
                let newProgress = self.displayedTime / self.duration
                self.progress = newProgress
                
                // Update chapter index based on current time (remote mode)
                self.updateChapterIndexBasedOnTime(self.displayedTime)
            }
        }
    }

    func stopDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = nil
    }

    /// Starts or stops the display interpolation timer based on current state.
    /// The timer should only run when in remote mode, actively playing, with a valid duration.
    /// This avoids thousands of unnecessary CPU wakeups per hour on Apple Watch.
    func updateDisplayTimerIfNeeded() {
        let shouldRun = (mode == .remote && isPlaying && duration > 0)
        if shouldRun && displayTimer == nil {
            startDisplayTimer()
        } else if !shouldRun && displayTimer != nil {
            stopDisplayTimer()
        }
    }

    func makeRemoteTransportControlMessage(action: String) -> [String: Any] {
        var payload: [String: Any] = [
            "action": action,
            "timestamp": Date().timeIntervalSince1970
        ]

        if let contentID = remoteContentID, let contentType = remoteContentType, contentType != "none" {
            payload["contentId"] = contentID.uuidString
            payload["contentType"] = contentType
        } else if let currentAudiobook {
            payload["contentId"] = currentAudiobook.id.uuidString
            payload["contentType"] = "audiobook"
        }

        let requestedTime = max(0, duration > 0 ? min(displayedTime, duration) : displayedTime)
        if requestedTime > 0 {
            payload["currentTime"] = requestedTime
        }

        if let remoteContentTitle {
            payload["contentTitle"] = remoteContentTitle
        }

        return payload
    }

    /// Queues the Watch's full speed map for the iPhone, replacing any undelivered earlier map.
    func sendPlaybackSpeeds(_ entries: [[String: Any]]) {
        guard !entries.isEmpty, let session, session.activationState == .activated else { return }
        for transfer in session.outstandingUserInfoTransfers where transfer.userInfo["action"] as? String == "playbackSpeeds" {
            transfer.cancel()
        }
        _ = session.transferUserInfo(["action": "playbackSpeeds", "speeds": entries])
    }

    func sendMessage(_ message: [String: Any], allowBackgroundDelivery: Bool = false, isHeldReplay: Bool = false) {
        let action = message["action"] as? String ?? "unknown"
        let holdable = !isHeldReplay && Self.liveTransportActions.contains(action)

        guard let session = session else {
            if allowBackgroundDelivery && isBackgroundDeliverableAction(action) {
                enqueuePendingOp(message)
                Log.info("📤 No session; queued pending op for \(action)")
                return
            }
            if holdable { holdTransport(message); return }
            Log.error("⌚ No WCSession available for action \(action)")
            if startLocalFallbackForFailedPlay(message, trigger: .noSession) { return }
            infoMessage = "iPhone not reachable"
            offerLocalPlaybackFallbackIfAvailable(reason: "no session for \(action)")
            scheduleInfoClear()
            // Synthesize an error so control-specific reverts can occur
            let err = NSError(domain: "WCSession", code: -1, userInfo: [NSLocalizedDescriptionKey: "No session"])
            handleSendMessageError(message: message, error: err)
            return
        }

        guard session.isReachable else {
            if allowBackgroundDelivery && isBackgroundDeliverableAction(action) {
                _ = session.transferUserInfo(message)
                Log.info("📤 Queued \(action) via transferUserInfo (iPhone unreachable)")
                offerLocalPlaybackFallbackIfAvailable(reason: "queued \(action) while iPhone unreachable")
                return
            }
            if holdable { holdTransport(message); return }
            Log.error("⌚ iPhone not reachable for action \(action)")
            if startLocalFallbackForFailedPlay(message, trigger: .unreachable) { return }
            infoMessage = "iPhone not reachable"
            offerLocalPlaybackFallbackIfAvailable(reason: "iPhone unreachable for \(action)")
            scheduleInfoClear()
            // Synthesize an error so control-specific reverts can occur
            let err = NSError(domain: "WCSession", code: -2, userInfo: [NSLocalizedDescriptionKey: "iPhone not reachable"])
            handleSendMessageError(message: message, error: err)
            return
        }

        session.sendMessage(message, replyHandler: { reply in
            // Apply reply immediately for responsive UI
            DispatchQueue.main.async { [weak self] in
                self?.handleMessage(reply)
            }
        }) { [weak self] error in
            Log.error("⌚ Failed to send action \(action): \(error.localizedDescription)")
            if allowBackgroundDelivery && self?.isBackgroundDeliverableAction(action) == true {
                // Hand it to the durable queue now rather than waiting for the next
                // reachability change (which may be a background wake with no flush).
                if session.activationState == .activated {
                    _ = session.transferUserInfo(message)
                    Log.info("📤 sendMessage failed; queued \(action) via transferUserInfo")
                } else {
                    self?.enqueuePendingOp(message)
                    Log.info("📤 sendMessage failed; queued pending op for \(action)")
                }
                DispatchQueue.main.async {
                    self?.offerLocalPlaybackFallbackIfAvailable(reason: "send failed for queued \(action)")
                }
                return
            }
            DispatchQueue.main.async {
                // A failed Play tap starts the Watch's own copy right away when there is one
                // (reachability flaps, so waiting for the iPhone again is what failed taps 1 and 2).
                // Only when the command certainly never left the Watch: after a reply timeout the
                // iPhone may be starting playback, and both must not play.
                let nsError = error as NSError
                if WatchRemotePlayFallback.isNonDeliveryError(domain: nsError.domain, code: nsError.code),
                   self?.startLocalFallbackForFailedPlay(message, trigger: .sendFailed) == true { return }
                self?.offerLocalPlaybackFallbackIfAvailable(reason: "send failed for \(action)")
                self?.handleSendMessageError(message: message, error: error)
            }
        }
    }

    // MARK: - Held transport taps (5 s retry window)

    func holdTransport(_ message: [String: Any]) {
        heldTransport.hold(message, now: Date().timeIntervalSince1970)
        if heldTransport.isEmpty {
            // The tap cancelled a held one (e.g. pause then play): nothing left to send.
            stopHeldTransportTimer()
            if infoMessage == "Connecting to iPhone…" { infoMessage = nil }
            return
        }
        infoMessage = "Connecting to iPhone…"
        guard heldTransportTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.pollHeldTransport()
        }
        RunLoop.main.add(timer, forMode: .common)
        heldTransportTimer = timer
    }

    /// Called from the poll timer and from `sessionReachabilityDidChange`.
    func pollHeldTransport() {
        guard !heldTransport.isEmpty else { stopHeldTransportTimer(); return }
        let now = Date().timeIntervalSince1970
        if session?.isReachable == true {
            let (ready, expired) = heldTransport.drain(now: now)
            stopHeldTransportTimer()
            if infoMessage == "Connecting to iPhone…" { infoMessage = nil }
            if !expired.isEmpty { failHeldTransport(expired, revert: true, announce: true) }
            for message in ready { sendMessage(message, isHeldReplay: true) }
        } else {
            let expired = heldTransport.removeExpired(now: now)
            if !expired.isEmpty { failHeldTransport(expired, revert: true, announce: true) }
            if heldTransport.isEmpty { stopHeldTransportTimer() }
        }
    }

    /// Drops held taps. `revert` runs the usual optimistic-state revert; `announce` also shows
    /// "iPhone not reachable" and offers the local fallback (once, not per command).
    func dropHeldTransport(revert: Bool, announce: Bool) {
        let all = heldTransport.removeAll()
        stopHeldTransportTimer()
        if infoMessage == "Connecting to iPhone…" { infoMessage = nil }
        if !all.isEmpty { failHeldTransport(all, revert: revert, announce: announce) }
    }

    private func stopHeldTransportTimer() {
        heldTransportTimer?.invalidate()
        heldTransportTimer = nil
    }

    private func failHeldTransport(_ messages: [[String: Any]], revert: Bool, announce: Bool) {
        var messages = messages
        var announce = announce
        if announce {
            // Only an expired window (announce) falls back; a cancelled tap (revert only) does not.
            let before = messages.count
            messages.removeAll { startLocalFallbackForFailedPlay($0, trigger: .heldWindowExpired) }
            if messages.count < before {
                announce = false
                if messages.isEmpty { return }
            }
        }
        if announce {
            Log.error("⌚ iPhone not reachable after retry window; \(messages.count) held transport command(s) failed")
            infoMessage = "iPhone not reachable"
            offerLocalPlaybackFallbackIfAvailable(reason: "iPhone unreachable after retry window")
            scheduleInfoClear()
        } else if infoMessage == "Connecting to iPhone…" {
            infoMessage = nil
        }
        guard revert else { return }
        let err = NSError(domain: "WCSession", code: -2, userInfo: [NSLocalizedDescriptionKey: "iPhone not reachable"])
        for message in messages { handleSendMessageError(message: message, error: err) }
    }

    func isBackgroundDeliverableAction(_ action: String) -> Bool {
        backgroundDeliverableActions.contains(action)
    }

    func applyEpochIfNeeded(from message: [String: Any]) {
        guard let epoch = message["epoch"] as? String, lastRemoteEpoch != epoch else { return }

        Log.info("⌚ New epoch detected. Resetting sequence tracking. prev=\(lastRemoteEpoch ?? "nil") new=\(epoch)")
        lastRemoteEpoch = epoch
        lastRemoteSeq = -1
        laneSequences.removeAll()
        lastLaneProcessedAt.removeAll()
    }
    
    /// A Play tap in remote mode could not reach the iPhone. When the shown episode/audiobook is also
    /// stored on the Watch, start it here (same path as a user-initiated local start: newer of the
    /// iPhone's and the Watch's position, switch to local mode, iPhone told to stop). Returns true when
    /// the Watch took over; the caller then skips the revert. The failed command is never replayed:
    /// live transport commands are not queued, `setMode(.local)` drops any held ones, and the pending
    /// tap intent is cleared here.
    @discardableResult
    func startLocalFallbackForFailedPlay(_ message: [String: Any], trigger: WatchRemotePlayFallback.Trigger) -> Bool {
        let action = message["action"] as? String ?? "unknown"
        let fallbackItem: WatchRemotePlayFallback.Item? = {
            if let remoteContentID, let remoteContentType,
               let item = WatchRemotePlayFallback.item(contentID: remoteContentID.uuidString, contentType: remoteContentType) {
                return item
            }
            return currentAudiobook.map { .audiobook($0.id) }
        }()
        let decision = WatchRemotePlayFallback.decide(
            message: message,
            trigger: trigger,
            isRemoteMode: mode == .remote,
            currentlyPlaying: isPlaying,
            intent: pendingRemotePlayIntent,
            fallbackItem: fallbackItem,
            hasLocalEpisode: { [audioManager] in audioManager.hasLocalEpisodeFile(for: $0) },
            hasLocalAudiobook: { [audioManager] in audioManager.hasLocalAudioFile(for: $0) }
        )
        switch decision {
        case .skip(let reason):
            if reason != .notAPlayCommand {
                Log.info("⌚ Local play fallback skipped: trigger=\(trigger.rawValue) action=\(action) reason=\(reason.rawValue)")
            }
            return false
        case .startLocally(let item):
            Log.info("⌚ Local play fallback START: trigger=\(trigger.rawValue) action=\(action) \(item.label)=\(item.id.uuidString.prefix(8)); iPhone unreachable, starting the Watch copy")
            clearRemotePlayIntent()
            let started: Bool
            switch item {
            case .episode(let id):
                started = playLocalEpisode(episode: buildPlayableEpisode(episodeId: id), sourceList: "remotePlayFallback")
            case .audiobook(let id):
                started = playLocal(id: id, autoplay: true)
            }
            guard started else {
                Log.error("⌚ Local play fallback FAILED to start \(item.label)=\(item.id.uuidString.prefix(8)); reverting the tap")
                return false
            }
            if infoMessage == "iPhone not reachable" || infoMessage == "Connecting to iPhone…" { infoMessage = nil }
            return true
        }
    }

    func handleSendMessageError(message: [String: Any], error: Error) {
        guard let action = message["action"] as? String else { return }
        
        // Revert optimistic changes for playback control actions that failed
        switch action {
        case "play", "pause", "playPause":
            // Restore the pre-tap value from the command's intent instead of toggling, so a
            // second failure (or an already-reconciled state) cannot flip it the wrong way.
            let restored = Self.playingStateAfterFailedTransport(action: action, currentlyPlaying: isPlaying)
            clearRemotePlayIntent()
            isPlaying = restored
            anchorIsPlaying = restored
            anchorTime = displayedTime
            anchorDate = Date()
            updateRemotePresentationState(isPlaying: restored)
            updateDisplayTimerIfNeeded()
            Log.info("⌚ Reverted optimistic \(action) due to send error: \(error.localizedDescription)")
            requestiPhoneStatus()

        case "skipForward", "skipBackward", "seek":
            // For seek operations, request full status to resync
            Log.info("⌚ Requesting status resync due to failed \(action): \(error.localizedDescription)")
            requestiPhoneStatus()
            
        default:
            break
        }
    }
    
    /// The isPlaying value before a failed transport tap: a failed "play" was paused, a failed
    /// "pause" was playing. "playPause" (older flow) has no intent, so it toggles.
    nonisolated static func playingStateAfterFailedTransport(action: String, currentlyPlaying: Bool) -> Bool {
        switch action {
        case "play": return false
        case "pause": return true
        default: return !currentlyPlaying
        }
    }

    func requestiPhoneStatus() {
        requestiPhoneStatusWithValidation(force: true, origin: .manual)
    }

    // MARK: - Remote play intent

    nonisolated static func isTransferBookkeepingAction(_ action: String) -> Bool {
        action.hasPrefix("transfer")
            || action.hasPrefix("episodeTransfer")
            || action == "segmentProgress"
            || action == "segmentManifest"
    }

    enum RemotePlayDecision: Equatable {
        case apply(clearIntent: Bool)
        case ignore
    }

    /// Pure decision: should an incoming remote isPlaying value override an optimistic tap?
    nonisolated static func remotePlayDecision(incoming: Bool, intent: Bool?, elapsed: TimeInterval, grace: TimeInterval) -> RemotePlayDecision {
        guard let intent else { return .apply(clearIntent: false) }
        if incoming == intent { return .apply(clearIntent: true) }
        if elapsed < grace { return .ignore }
        return .apply(clearIntent: true)
    }

    func beginRemotePlayIntent(_ isPlaying: Bool) {
        pendingRemotePlayIntent = isPlaying
        pendingRemotePlayIntentAt = Date()
        pendingRemotePlayIntentExpiryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pendingRemotePlayIntent != nil else { return }
            Log.info("⌚ Play intent not confirmed by iPhone within grace window - requesting status")
            self.clearRemotePlayIntent()
            self.requestiPhoneStatus()
        }
        pendingRemotePlayIntentExpiryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.remotePlayIntentGraceInterval, execute: work)
    }

    func clearRemotePlayIntent() {
        pendingRemotePlayIntent = nil
        pendingRemotePlayIntentExpiryWorkItem?.cancel()
        pendingRemotePlayIntentExpiryWorkItem = nil
    }

    func shouldApplyRemoteIsPlaying(_ incoming: Bool, source: String) -> Bool {
        let decision = Self.remotePlayDecision(
            incoming: incoming,
            intent: pendingRemotePlayIntent,
            elapsed: Date().timeIntervalSince(pendingRemotePlayIntentAt),
            grace: Self.remotePlayIntentGraceInterval
        )
        switch decision {
        case .apply(let clearIntent):
            if clearIntent { clearRemotePlayIntent() }
            return true
        case .ignore:
            Log.info("⌚ Ignoring isPlaying=\(incoming) from \(source) while tap intent=\(pendingRemotePlayIntent ?? false) awaits iPhone")
            return false
        }
    }

    func shouldSkipStatusRequest(for origin: StatusRequestOrigin, reason: String, payload: [String: Any]) -> Bool {
        if payload["progressCandidate"] != nil {
            return false
        }
        guard origin == .automatic, mode == .local else { return false }
        Log.connectivity("⌚ Skipping automatic status request (\(reason)) while in local mode")
        return true
    }

    func shouldSendStatusRequest(force: Bool, reason: String) -> Bool {
        let now = Date().timeIntervalSince1970
        if !force && now - lastStatusRequestSentAt < statusRequestDedupWindow {
            Log.connectivity("⌚ Skipping duplicate status request (\(reason)); last sent \(String(format: "%.2f", now - lastStatusRequestSentAt))s ago")
            return false
        }
        lastStatusRequestSentAt = now
        return true
    }

    func interactivePhoneRequestAvailabilityMessage() -> String? {
        guard WCSession.isSupported() else {
            return "Watch connectivity is unavailable on this Apple Watch."
        }

        let activeSession = session ?? WCSession.default

        guard activeSession.activationState == .activated else {
            return "Connecting to your iPhone. Open Audara on your iPhone and try again."
        }

        guard activeSession.isCompanionAppInstalled else {
            return "Audara is not installed on your iPhone."
        }

        guard activeSession.isReachable else {
            return "iPhone not reachable. Open Audara on your iPhone and try again."
        }

        return nil
    }


    func updateConnectionStatus() {
        guard let session = session else {
            connectionStatus = "No Session"
            isConnected = false
            return
        }

        switch session.activationState {
        case .activated:
            if session.isReachable {
                connectionStatus = "Connected"
                isConnected = true
            } else {
                connectionStatus = "iPhone not reachable"
                isConnected = false
            }
        case .inactive:
            connectionStatus = "Inactive"
            isConnected = false
        case .notActivated:
            connectionStatus = "Not activated"
            isConnected = false
        @unknown default:
            connectionStatus = "Unknown"
            isConnected = false
        }
    }


}
