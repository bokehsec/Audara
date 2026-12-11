import SwiftUI
import WatchConnectivity
import Combine
import Foundation
import CryptoKit
import WatchKit

extension WatchViewModel {
    private func cleanedNonPlaceholderTitle(_ value: Any?, audiobookId: UUID) -> String? {
        guard let string = value as? String else { return nil }
        let cleaned = sanitizeTitle(string).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned == "Audio \(audiobookId.uuidString.prefix(4))" {
            return nil
        }
        if cleaned == "Audiobook \(audiobookId.uuidString.prefix(8))" {
            return nil
        }
        return cleaned
    }

    private func resolvedLocalAudiobookTitle(
        id: UUID,
        meta: [String: Any]?,
        snapshot: WatchAudiobook?,
        isPreparingForPlayback: Bool
    ) -> String {
        if let title = cleanedNonPlaceholderTitle(meta?["title"], audiobookId: id) {
            return title
        }
        if let title = cleanedNonPlaceholderTitle(snapshot?.title, audiobookId: id) {
            return title
        }
        if let title = cleanedNonPlaceholderTitle(syncTitleByBook[id], audiobookId: id) {
            return title
        }
        return isPreparingForPlayback ? "Syncing audiobook..." : "Audiobook"
    }

    func loadContinueListeningItems(downloadInventory: WatchLocalDownloadInventory? = nil) -> [WatchContinueListeningItem] {
        let localAudio = downloadInventory.map { (audiobookBytes: $0.audiobookBytes, episodeFileUpdatedAt: $0.episodeFileUpdatedAt) }
            ?? Self.scanLocalAudioFilesForContinueListening()
        func snapshot(for id: UUID) -> WatchAudiobook? {
            if let downloadInventory { return downloadInventory.snapshots[id] }
            return WatchPersistenceManager.shared.loadSnapshot(id: id)
        }
        let iphoneItems = loadIPhoneContinueListening()
        // Both phone lists feed the episode position (newest entry wins; see WatchEpisodePositionResolver).
        let phonePositionEntries = iphoneItems + loadIPhoneOnDeck()
        var mergedItemsByID: [UUID: WatchContinueListeningItem] = [:]

        func mergedAudiobookItem(id: UUID, iphoneEntry: [String: Any]) -> WatchContinueListeningItem? {
            guard downloadInventory?.audiobookIDs.contains(id) ?? audioManager.hasLocalAudioFile(for: id) else { return nil }

            let meta = UserDefaults.standard.dictionary(forKey: "local_meta_\(id.uuidString)")
            let snapshot = snapshot(for: id)
            guard !UserDefaults.standard.bool(forKey: "audiobook_completed_\(id.uuidString)") else { return nil }
            guard snapshot?.isCompleted != true else { return nil }
            let phonePosition = iphoneEntry["position"] as? Double ?? 0
            let phoneUpdatedAtSeconds = iphoneEntry["positionUpdatedAt"] as? Double ?? 0
            let localPosition = UserDefaults.standard.double(forKey: "position_\(id.uuidString)")
            let localUpdatedAtSeconds = UserDefaults.standard.double(forKey: "position_updated_\(id.uuidString)")

            let usePhonePosition = phonePosition > 0 && phoneUpdatedAtSeconds >= localUpdatedAtSeconds
            let resolvedPosition = usePhonePosition ? phonePosition : localPosition
            guard resolvedPosition > 0 else { return nil }

            let localDuration = meta?["duration"] as? Double ?? snapshot?.duration ?? 0
            let phoneDuration = iphoneEntry["duration"] as? Double ?? 0
            let resolvedDuration = phoneDuration > 0 ? phoneDuration : localDuration
            if resolvedDuration > 0, resolvedPosition >= resolvedDuration * continueListeningBookCompletionThreshold {
                return nil
            }

            let resolvedTitle = cleanedNonPlaceholderTitle(iphoneEntry["title"], audiobookId: id)
                ?? resolvedLocalAudiobookTitle(
                    id: id,
                    meta: meta,
                    snapshot: snapshot,
                    isPreparingForPlayback: false
                )

            let phoneSubtitle = (iphoneEntry["subtitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let localSubtitle = (meta?["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let snapshotSubtitle = snapshot?.author?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedSubtitle = phoneSubtitle?.isEmpty == false ? phoneSubtitle : (localSubtitle?.isEmpty == false ? localSubtitle : snapshotSubtitle)

            let activityDateSeconds = max(phoneUpdatedAtSeconds, localUpdatedAtSeconds)
            let activityDate = activityDateSeconds > 0 ? Date(timeIntervalSince1970: activityDateSeconds) : .distantPast

            return WatchContinueListeningItem(
                id: id,
                kind: .audiobook,
                title: resolvedTitle,
                subtitle: resolvedSubtitle,
                duration: resolvedDuration,
                position: resolvedPosition,
                activityDate: activityDate,
                artwork: snapshot?.artwork
            )
        }

        func mergedEpisodeItem(id: UUID, iphoneEntry: [String: Any], fileUpdatedAt: Date? = nil) -> WatchContinueListeningItem? {
            guard downloadInventory?.episodeIDs.contains(id) ?? audioManager.hasLocalEpisodeFile(for: id) else { return nil }
            guard !UserDefaults.standard.bool(forKey: "episode_played_\(id.uuidString)") else { return nil }
            guard !UserDefaults.standard.bool(forKey: "episode_archived_\(id.uuidString)") else { return nil }

            let meta = UserDefaults.standard.dictionary(forKey: "local_episode_meta_\(id.uuidString)")
            let phoneUpdatedAtSeconds = iphoneEntry["positionUpdatedAt"] as? Double ?? 0
            let localUpdatedAtSeconds = UserDefaults.standard.double(forKey: "episode_position_updated_\(id.uuidString)")

            let resolvedPosition = WatchEpisodePositionResolver
                .resolveStored(for: id, phoneEntries: phonePositionEntries)
                .position
            guard resolvedPosition > 0 else { return nil }

            let localDuration = meta?["duration"] as? Double ?? 0
            let phoneDuration = iphoneEntry["duration"] as? Double ?? 0
            let resolvedDuration = phoneDuration > 0 ? phoneDuration : localDuration
            if resolvedDuration > 0, resolvedPosition >= resolvedDuration * continueListeningEpisodeCompletionThreshold {
                return nil
            }

            let phoneTitle = (iphoneEntry["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let localTitle = (meta?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = phoneTitle?.isEmpty == false ? phoneTitle! : (localTitle?.isEmpty == false ? localTitle! : "Episode")

            let phoneSubtitle = (iphoneEntry["subtitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let localSubtitle = (meta?["podcastTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedSubtitle = phoneSubtitle?.isEmpty == false ? phoneSubtitle : localSubtitle

            let phoneActivityDate = phoneUpdatedAtSeconds > 0 ? Date(timeIntervalSince1970: phoneUpdatedAtSeconds) : .distantPast
            let localActivityDate = localUpdatedAtSeconds > 0 ? Date(timeIntervalSince1970: localUpdatedAtSeconds) : .distantPast
            let activityDate = max(fileUpdatedAt ?? .distantPast, max(phoneActivityDate, localActivityDate))
            let artwork = downloadInventory == nil ? (Self.loadEpisodeArtworkData(for: id) ?? Self.episodeArtworkData(from: meta)) : nil

            return WatchContinueListeningItem(
                id: id,
                kind: .episode,
                title: resolvedTitle,
                subtitle: resolvedSubtitle,
                duration: resolvedDuration,
                position: resolvedPosition,
                activityDate: activityDate,
                artwork: artwork
            )
        }

        for entry in iphoneItems {
            guard let idString = entry["id"] as? String,
                  let id = UUID(uuidString: idString) else { continue }

            switch entry["contentType"] as? String ?? "" {
            case "audiobook":
                if let item = mergedAudiobookItem(id: id, iphoneEntry: entry) {
                    mergedItemsByID[id] = item
                }
            case "podcastEpisode":
                if let item = mergedEpisodeItem(id: id, iphoneEntry: entry, fileUpdatedAt: localAudio.episodeFileUpdatedAt[id]) {
                    mergedItemsByID[id] = item
                }
            default:
                continue
            }
        }

        for (bookId, bytes) in localAudio.audiobookBytes where bytes > 0 {
            guard mergedItemsByID[bookId] == nil else { continue }
            let snapshot = snapshot(for: bookId)
            guard !UserDefaults.standard.bool(forKey: "audiobook_completed_\(bookId.uuidString)") else { continue }
            guard snapshot?.isCompleted != true else { continue }

            let position = UserDefaults.standard.double(forKey: "position_\(bookId.uuidString)")
            guard position > 0 else { continue }

            let meta = UserDefaults.standard.dictionary(forKey: "local_meta_\(bookId.uuidString)")
            let title = resolvedLocalAudiobookTitle(
                id: bookId,
                meta: meta,
                snapshot: snapshot,
                isPreparingForPlayback: false
            )
            let duration = meta?["duration"] as? Double ?? 0
            if duration > 0, position >= duration * continueListeningBookCompletionThreshold {
                continue
            }

            let updatedAtSeconds = UserDefaults.standard.double(forKey: "position_updated_\(bookId.uuidString)")
            let updatedAt = updatedAtSeconds > 0 ? Date(timeIntervalSince1970: updatedAtSeconds) : .distantPast
            let author = (meta?["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitle = (author?.isEmpty == false) ? author : nil
            let artwork = snapshot?.artwork

            mergedItemsByID[bookId] = WatchContinueListeningItem(
                id: bookId,
                kind: .audiobook,
                title: title,
                subtitle: subtitle,
                duration: duration,
                position: position,
                activityDate: updatedAt,
                artwork: artwork
            )
        }

        for (episodeId, fileUpdatedAt) in localAudio.episodeFileUpdatedAt {
            guard mergedItemsByID[episodeId] == nil else { continue }
            guard !UserDefaults.standard.bool(forKey: "episode_played_\(episodeId.uuidString)") else { continue }
            guard !UserDefaults.standard.bool(forKey: "episode_archived_\(episodeId.uuidString)") else { continue }
            guard let episodeEntry = buildEpisodeEntryForContinueListening(episodeId: episodeId, fileUpdatedAt: fileUpdatedAt, includesArtwork: downloadInventory == nil) else {
                continue
            }

            let episode = episodeEntry.episode
            mergedItemsByID[episodeId] = WatchContinueListeningItem(
                id: episode.id,
                kind: .episode,
                title: episode.title,
                subtitle: episode.podcastTitle,
                duration: episode.duration,
                position: episode.currentTime,
                activityDate: episodeEntry.activityDate,
                artwork: episode.artworkData
            )
        }

        return Self.sortContinueListeningItems(Array(mergedItemsByID.values), limit: continueListeningLimit)
    }

    /// Builds the Watch's local On Deck list: the iPhone's On Deck queue intersected with
    /// episodes whose audio is actually downloaded to the Watch. Episodes still queued on
    /// the phone but not yet synced are deliberately omitted — this screen is the offline
    /// "ready to play right now" list, so anything it shows must be playable without the
    /// phone. Queue order from the phone payload is preserved.
    func loadLocalOnDeckItems() -> [WatchOnDeckItem] {
        let onDeckEntries = loadIPhoneOnDeck()
        let phonePositionEntries = onDeckEntries + loadIPhoneContinueListening()
        return onDeckEntries.compactMap { entry -> WatchOnDeckItem? in
            guard let idString = entry["id"] as? String,
                  let id = UUID(uuidString: idString),
                  (entry["contentType"] as? String ?? "podcastEpisode") == "podcastEpisode" else {
                return nil
            }

            // Only episodes with local audio qualify.
            guard audioManager.hasLocalEpisodeFile(for: id) else { return nil }

            // Respect locally-applied played/removed state so an episode dismissed on the
            // Watch disappears immediately rather than lingering until the next payload.
            guard !UserDefaults.standard.bool(forKey: "episode_played_\(id.uuidString)") else { return nil }
            guard !UserDefaults.standard.bool(forKey: "episode_archived_\(id.uuidString)") else { return nil }

            let meta = UserDefaults.standard.dictionary(forKey: "local_episode_meta_\(id.uuidString)")

            let phoneTitle = (entry["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let localTitle = (meta?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = phoneTitle?.isEmpty == false ? phoneTitle! : (localTitle?.isEmpty == false ? localTitle! : "Episode")

            let phoneSubtitle = (entry["subtitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let localSubtitle = (meta?["podcastTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let podcastTitle = phoneSubtitle?.isEmpty == false ? phoneSubtitle : localSubtitle

            // Newer position wins (phone lists vs. the Watch's own), the same rule playback starts with.
            let position = WatchEpisodePositionResolver
                .resolveStored(for: id, phoneEntries: phonePositionEntries)
                .position

            let duration = (entry["duration"] as? Double).flatMap { $0 > 0 ? $0 : nil }
                ?? meta?["duration"] as? Double
                ?? 0

            return WatchOnDeckItem(
                id: id,
                title: title,
                podcastTitle: podcastTitle,
                duration: duration,
                currentTime: position,
                hasLocalFile: true,
                artworkData: Self.loadEpisodeArtworkData(for: id) ?? Self.episodeArtworkData(from: meta)
            )
        }
    }

    func playContinueListeningItem(_ item: WatchContinueListeningItem) -> Bool {
        switch item.kind {
        case .audiobook:
            return playLocal(id: item.contentID)
        case .episode:
            // The row can be listed from the phone's position alone (the Watch may have no stored
            // position yet), so a tap must not depend on one: build the episode from local metadata
            // plus the resolved start position.
            // `playLocalEpisode` checks the file on disk and logs why when it cannot play.
            let episode = buildPlayableEpisode(episodeId: item.contentID)
            return playLocalEpisode(episode: episode, sourceList: "continueListening")
        }
    }

    /// All phone-side episode positions the Watch knows about (Continue Listening + On Deck lists).
    func phoneEpisodePositionEntries() -> [[String: Any]] {
        loadIPhoneContinueListening() + loadIPhoneOnDeck()
    }

    /// Builds a `WatchEpisode` for playback from local metadata and the newer-wins start position.
    /// Unlike `buildEpisodeEntryForContinueListening` it does not require a Watch-stored position
    /// and does not filter on played/archived: it is used for taps on an already-listed episode.
    /// File presence is checked by `playLocalEpisode`, which logs the reason when it cannot play.
    func buildPlayableEpisode(episodeId: UUID, includesArtwork: Bool = true) -> WatchEpisode {
        let idString = episodeId.uuidString

        let meta = UserDefaults.standard.dictionary(forKey: "local_episode_meta_\(idString)")
        let podcastId = (meta?["podcastId"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        let phoneEntries = phoneEpisodePositionEntries()
        let resolution = WatchEpisodePositionResolver.resolveStored(for: episodeId, phoneEntries: phoneEntries)
        let phoneDuration = phoneEntries
            .first { ($0["id"] as? String) == idString }
            .flatMap { $0["duration"] as? Double } ?? 0
        let localDuration = meta?["duration"] as? Double ?? 0

        return WatchEpisode(
            id: episodeId,
            podcastId: podcastId,
            title: meta?["title"] as? String ?? "Episode",
            podcastTitle: meta?["podcastTitle"] as? String,
            duration: localDuration > 0 ? localDuration : phoneDuration,
            currentTime: resolution.position,
            artworkData: includesArtwork ? (Self.loadEpisodeArtworkData(for: episodeId) ?? Self.episodeArtworkData(from: meta)) : nil
        )
    }

    static func sortContinueListeningItems(
        _ items: [WatchContinueListeningItem],
        limit: Int = 10
    ) -> [WatchContinueListeningItem] {
        let sorted = items.sorted { lhs, rhs in
            if lhs.activityDate != rhs.activityDate {
                return lhs.activityDate > rhs.activityDate
            }
            let titleOrder = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
            if titleOrder != .orderedSame {
                return titleOrder == .orderedAscending
            }
            return lhs.id < rhs.id
        }
        return Array(sorted.prefix(max(0, limit)))
    }

    /// Pure disk scan of local audio files. `nonisolated static` so callers on the wake/reconnect
    /// hot path can run it off the main actor instead of blocking touch handling.
    nonisolated static func scanLocalAudioFilesForContinueListening() -> (
        audiobookBytes: [UUID: Int64],
        episodeFileUpdatedAt: [UUID: Date]
    ) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: docs,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey],
            options: .skipsHiddenFiles
        )) ?? []

        var audiobookBytes: [UUID: Int64] = [:]
        var episodeFileUpdatedAt: [UUID: Date] = [:]

        let audioExtensions: Set<String> = ["m4a", "mp3", "mp4", "aac", "wav", "aiff", "caf"]
        for url in urls where audioExtensions.contains(url.pathExtension.lowercased()) {
            let base = url.deletingPathExtension().lastPathComponent
            let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0

            if base.hasPrefix("episode_") {
                let episodeIdString = String(base.dropFirst("episode_".count))
                guard let episodeId = UUID(uuidString: episodeIdString) else { continue }

                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
                let updatedAt = values?.contentModificationDate ?? values?.creationDate ?? Date.distantPast
                let existingDate = episodeFileUpdatedAt[episodeId] ?? .distantPast
                episodeFileUpdatedAt[episodeId] = max(existingDate, updatedAt)
                continue
            }

            let baseIdString: String
            if let range = base.range(of: "_segment_") {
                baseIdString = String(base[..<range.lowerBound])
            } else {
                baseIdString = base
            }
            guard let bookId = UUID(uuidString: baseIdString) else { continue }
            audiobookBytes[bookId, default: 0] += fileSize
        }

        return (audiobookBytes, episodeFileUpdatedAt)
    }

    func buildEpisodeEntryForContinueListening(
        episodeId: UUID,
        fileUpdatedAt: Date,
        includesArtwork: Bool = true
    ) -> (episode: WatchEpisode, activityDate: Date)? {
        let idString = episodeId.uuidString
        guard !UserDefaults.standard.bool(forKey: "episode_played_\(idString)") else { return nil }
        guard !UserDefaults.standard.bool(forKey: "episode_archived_\(idString)") else { return nil }
        let currentTime = UserDefaults.standard.double(forKey: "episode_position_\(idString)")
        guard currentTime > 0 else { return nil }

        let meta = UserDefaults.standard.dictionary(forKey: "local_episode_meta_\(idString)")
        let title = meta?["title"] as? String ?? "Episode"
        let podcastTitle = meta?["podcastTitle"] as? String
        let podcastIdString = meta?["podcastId"] as? String ?? ""
        let podcastId = UUID(uuidString: podcastIdString) ?? UUID()
        let duration = meta?["duration"] as? Double ?? 0
        let artworkData = includesArtwork ? (Self.loadEpisodeArtworkData(for: episodeId) ?? Self.episodeArtworkData(from: meta)) : nil
        if duration > 0, currentTime >= duration * continueListeningEpisodeCompletionThreshold {
            return nil
        }

        let updatedAtSeconds = UserDefaults.standard.double(forKey: "episode_position_updated_\(idString)")
        let updatedAt = updatedAtSeconds > 0 ? Date(timeIntervalSince1970: updatedAtSeconds) : .distantPast
        let activityDate = max(fileUpdatedAt, updatedAt)

        return (
            WatchEpisode(
                id: episodeId,
                podcastId: podcastId,
                title: title,
                podcastTitle: podcastTitle,
                duration: duration,
                currentTime: currentTime,
                artworkData: artworkData
            ),
            activityDate
        )
    }

    func loadLocalItems() -> [LocalItem] {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let urls = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles)) ?? []
        var sizeById: [UUID: Int64] = [:]
        var segmentsByBook: [UUID: [String]] = [:]
        
        for url in urls where url.pathExtension.lowercased() == "m4a" {
            let base = url.deletingPathExtension().lastPathComponent
            let baseIdString: String
            if let r = base.range(of: "_segment_") { 
                baseIdString = String(base[..<r.lowerBound])
                // Track segments per book
                if let id = UUID(uuidString: baseIdString) {
                    segmentsByBook[id, default: []].append(base)
                }
            } else { 
                baseIdString = base 
            }
            guard let id = UUID(uuidString: baseIdString) else { continue }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
            sizeById[id, default: 0] += size
        }
        
        // Also include audiobooks that are currently being synced but don't have files yet
        var allRelevantIds = Set(sizeById.keys)
        allRelevantIds.formUnion(syncingBookIds)
        allRelevantIds.formUnion(segmentManifests.keys)
        
        var items: [LocalItem] = []
        for id in allRelevantIds {
            let bytes = sizeById[id] ?? 0
            let meta = UserDefaults.standard.dictionary(forKey: "local_meta_\(id.uuidString)")
            let snapshot = WatchPersistenceManager.shared.loadSnapshot(id: id)
            guard !UserDefaults.standard.bool(forKey: "audiobook_completed_\(id.uuidString)") else { continue }
            guard snapshot?.isCompleted != true else { continue }
            let syncStatus = computeSyncStatus(for: id)
            let title = resolvedLocalAudiobookTitle(
                id: id,
                meta: meta,
                snapshot: snapshot,
                isPreparingForPlayback: syncingBookIds.contains(id) || segmentManifests[id] != nil
            )
            let author = (meta?["author"] as? String) ?? snapshot?.author
            let duration = (meta?["duration"] as? Double).flatMap { $0 > 0 ? $0 : nil } ?? snapshot?.duration ?? 0
            let position = UserDefaults.standard.double(forKey: "position_\(id.uuidString)")
            let artwork = snapshot?.artwork

            let segmentStatuses = computeSegmentSyncStatuses(for: id, segments: segmentsByBook[id] ?? [])

            // Only include items that have local files OR are being synced OR have segment manifests
            if bytes > 0 || syncingBookIds.contains(id) || segmentManifests[id] != nil {
                items.append(LocalItem(
                    id: id,
                    title: title,
                    author: author,
                    duration: duration,
                    fileSize: bytes,
                    position: position,
                    syncStatus: syncStatus,
                    segmentStatuses: segmentStatuses,
                    artwork: artwork
                ))
            }
        }
        return items.sorted { $0.title < $1.title }
    }
    
    /// Recovery only advertises content that can be reached in the existing local library.
    /// Call from presentation tasks/actions, never while rendering or as a reachability guess.
    func hasPlayableLocalDownloads() async -> Bool {
        // Capture view-model state before leaving the main actor. Snapshot reads and the
        // single Documents listing happen in the background, never in a render or tap.
        var manifestSegments = segmentManifests
        if let book = currentAudiobook, !book.segments.isEmpty,
           manifestSegments[book.id]?.isEmpty != false {
            manifestSegments[book.id] = book.segments
        }
        var candidateBookIDs = Set(syncingBookIds).union(segmentManifests.keys)
        for entry in loadIPhoneContinueListening() where entry["contentType"] as? String == "audiobook" {
            if let rawID = entry["id"] as? String, let id = UUID(uuidString: rawID) {
                candidateBookIDs.insert(id)
            }
        }
        let inventory = await Task.detached(priority: .utility) {
            WatchLocalDownloadInventory.scan(snapshotIDs: candidateBookIDs)
        }.value
        guard !Task.isCancelled else { return false }

        let libraryBookIDs = inventory.audiobookIDs.union(syncingBookIds).union(segmentManifests.keys)
        for id in libraryBookIDs {
            guard !UserDefaults.standard.bool(forKey: "audiobook_completed_\(id.uuidString)"),
                  inventory.snapshots[id]?.isCompleted != true else { continue }
            let segments = manifestSegments[id].flatMap { $0.isEmpty ? nil : $0 }
                ?? inventory.snapshots[id]?.segments ?? []
            if inventory.hasPlayableAudiobook(id: id, segments: segments) { return true }
        }

        var episodeIDs = Set(loadIPhoneOnDeck().compactMap { entry -> UUID? in
            guard (entry["contentType"] as? String ?? "podcastEpisode") == "podcastEpisode",
                  let rawID = entry["id"] as? String, let id = UUID(uuidString: rawID),
                  !UserDefaults.standard.bool(forKey: "episode_played_\(id.uuidString)"),
                  !UserDefaults.standard.bool(forKey: "episode_archived_\(id.uuidString)") else { return nil }
            return id
        })
        episodeIDs.formUnion(loadContinueListeningItems(downloadInventory: inventory)
            .filter { $0.kind == .episode }.map(\.contentID))
        let playlistEpisodeIDs = Set(playlists.flatMap(\.items).compactMap(\.episodeId))
        episodeIDs.formUnion(localEpisodes.filter { playlistEpisodeIDs.contains($0.id) }.map(\.id))
        return episodeIDs.contains { inventory.hasPlayableEpisode(id: $0) }
    }

    // MARK: - Sync Status Computation
    
    func computeSyncStatus(for audiobookId: UUID) -> WatchSyncStatus {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let monolithicFile = docs.appendingPathComponent("\(audiobookId.uuidString).m4a")
        let hasMonolithic = FileManager.default.fileExists(atPath: monolithicFile.path)

        // Check for segment files
        let urls = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        let segmentFiles = urls.filter {
            $0.lastPathComponent.hasPrefix("\(audiobookId.uuidString)_segment_") &&
            $0.pathExtension.lowercased() == "m4a"
        }

        if hasMonolithic {
            return .synced
        }

        let expectedSegments = expectedSegments(for: audiobookId)
        if !expectedSegments.isEmpty {
            if syncingBookIds.contains(audiobookId) {
                if let progress = transferProgressByBook[audiobookId] {
                    return .syncing(progress)
                }
                return .queued
            }

            // File presence by name isn't sufficient — a re-split on the phone can leave
            // stale files at the same filenames with regenerated segment IDs. Count only
            // files that actually validate against the current manifest.
            let validatedCount = expectedSegments.filter { segment in
                guard let fileInfo = WatchStorageManager.shared.segmentFileInfo(
                    audiobookId: audiobookId,
                    segmentIndex: segment.segmentIndex
                ) else { return false }
                return WatchAudioManager.segmentIdentityCheck(
                    expected: segment,
                    actualSegmentId: fileInfo.segmentId,
                    actualChecksum: fileInfo.checksum,
                    actualFileSize: fileInfo.size
                ).isUsable
            }.count

            if validatedCount >= expectedSegments.count {
                return .synced
            }

            if validatedCount > 0 {
                return .partial
            }

            return .notSynced
        }

        if syncingBookIds.contains(audiobookId) {
            if let progress = transferProgressByBook[audiobookId] {
                return .syncing(progress)
            }
            return .queued
        }

        if !segmentFiles.isEmpty {
            return .partial
        }

        // No local files found
        return .notSynced
    }
    
    func computeSegmentSyncStatuses(for audiobookId: UUID) -> [WatchSyncSegmentStatus] {
        // Get existing segments from local files
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let urls = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        var segments: [String] = []

        for url in urls where url.pathExtension.lowercased() == "m4a" {
            let base = url.deletingPathExtension().lastPathComponent
            if let r = base.range(of: "_segment_") {
                let baseIdString = String(base[..<r.lowerBound])
                if UUID(uuidString: baseIdString) == audiobookId {
                    segments.append(base)
                }
            }
        }

        return computeSegmentSyncStatuses(for: audiobookId, segments: segments)
    }

    func computeSegmentSyncStatuses(for audiobookId: UUID, segments: [String]) -> [WatchSyncSegmentStatus] {
        var segmentStatuses: [WatchSyncSegmentStatus] = []

        // Get expected segments from manifest/snapshot if available
        let expectedSegments = expectedSegments(for: audiobookId)
        if !expectedSegments.isEmpty {
            for segment in expectedSegments {
                // A file with the right name can still be stale (e.g. the phone re-split
                // this audiobook and regenerated segment IDs for the same indices), so
                // presence alone isn't enough — check identity the same way playback does.
                let hasSegment = WatchStorageManager.shared.segmentFileInfo(
                    audiobookId: audiobookId,
                    segmentIndex: segment.segmentIndex
                ).map { fileInfo in
                    WatchAudioManager.segmentIdentityCheck(
                        expected: segment,
                        actualSegmentId: fileInfo.segmentId,
                        actualChecksum: fileInfo.checksum,
                        actualFileSize: fileInfo.size
                    ).isUsable
                } ?? false

                let status: WatchSyncStatus
                if hasSegment {
                    status = .synced
                } else if syncingBookIds.contains(audiobookId) {
                    // Check if this specific segment is currently being transferred
                    if let progress = transferProgressByBook[audiobookId] {
                        status = .syncing(progress)
                    } else {
                        status = .queued
                    }
                } else {
                    status = .notSynced
                }

                segmentStatuses.append(WatchSyncSegmentStatus(
                    title: {
                        if segment.isChapterBased, let chapterTitle = segment.chapterTitle, !chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            return chapterTitle
                        }
                        return segment.title ?? "Chapter \(segment.segmentIndex + 1)"
                    }(),
                    index: segment.segmentIndex,
                    status: status,
                    fileSize: segment.fileSize,
                    isChapter: segment.isChapterBased
                ))
            }
        } else {
            // Infer segments from actual files
            for segmentFile in segments.sorted() {
                let parts = segmentFile.split(separator: "_")
                if parts.count >= 3, let index = Int(parts[2]) {
                    segmentStatuses.append(WatchSyncSegmentStatus(
                        title: "Segment \(index + 1)",
                        index: index,
                        status: .synced,
                        fileSize: nil,
                        isChapter: false
                    ))
                }
            }
        }

        return segmentStatuses.sorted { $0.index < $1.index }
    }

    private func expectedSegments(for audiobookId: UUID) -> [WatchAudioSegment] {
        if let segments = segmentManifests[audiobookId], !segments.isEmpty {
            return segments
        }
        if currentAudiobook?.id == audiobookId, let segments = currentAudiobook?.segments, !segments.isEmpty {
            return segments
        }
        return WatchPersistenceManager.shared.loadSnapshot(id: audiobookId)?.segments ?? []
    }

    func deleteLocalAudiobook(id: UUID) {
        Log.info("🗑️ Deleting local audiobook: \(id.uuidString)")

        // Prevent deletion of currently playing audiobook
        if let currentBook = currentAudiobook, currentBook.id == id {
            Log.info("⚠️ Cannot delete currently playing audiobook: \(id.uuidString)")
            return
        }

        audioManager.invalidateAudiobookFileCache(for: id)

        // Remove audio file from storage (async to avoid blocking UI)
        WatchStorageManager.shared.removeFileForAudiobookAsync(id: id) { [weak self] in
            self?.updateStorageInfo()
        }

        // Remove metadata from UserDefaults
        UserDefaults.standard.removeObject(forKey: "local_meta_\(id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "position_\(id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "position_updated_\(id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "audiobook_completed_\(id.uuidString)")

        // Remove preferred mode setting
        UserDefaults.standard.removeObject(forKey: "mode_\(id.uuidString)")
        segmentManifests.removeValue(forKey: id)
        pruneSegmentManifestCache()

        Log.info("✅ Successfully deleted local audiobook: \(id.uuidString)")
    }

    // MARK: - Authoritative Library Pruning

    /// Prunes local audio files that are no longer on the iPhone's authoritative
    /// Continue Listening + On Deck list, unless recently played, currently loaded,
    /// or explicitly marked for sync by the user.
    ///
    /// - Parameters:
    ///   - continueListening: Items from the iPhone's Continue Listening list.
    ///   - onDeck: Items from the iPhone's On Deck list.
    ///   - syncedAudiobookIds: Audiobook IDs the user has explicitly marked `shouldSyncToWatch`.
    ///   - syncedEpisodeIds: Episode IDs with active watch-sync intent.
    ///   - payloadIncludesSyncedContent: Whether the phone payload included the `syncedContent`
    ///     key at all. An audiobook with a stored segment manifest is only ever pruned on the
    ///     strength of an *affirmative absence* from this list — never on an older/incomplete
    ///     payload shape that doesn't carry this key.
    func pruneStaleLocalFiles(
        continueListening: [[String: Any]],
        onDeck: [[String: Any]],
        playlists: [[String: Any]] = [],
        syncedAudiobookIds: [String] = [],
        syncedEpisodeIds: [String] = [],
        payloadIncludesSyncedContent: Bool = false
    ) {
        // Build the set of authoritative IDs from CL, On Deck, playlist episodes, and
        // anything explicitly marked for sync — the last of these is what stops content the
        // user asked to sync (but hasn't played yet, or fell out of CL/On Deck) from being
        // deleted almost immediately after it arrives.
        let clAndOnDeckIDs: Set<UUID> = Set(
            (continueListening + onDeck).compactMap { entry -> UUID? in
                guard let idString = entry["id"] as? String else { return nil }
                return UUID(uuidString: idString)
            }
        )
        var authoritativeIDs = clAndOnDeckIDs

        let syncedAudiobookUUIDs = Set(syncedAudiobookIds.compactMap(UUID.init))
        let syncedEpisodeUUIDs = Set(syncedEpisodeIds.compactMap(UUID.init))
        authoritativeIDs.formUnion(syncedAudiobookUUIDs)
        authoritativeIDs.formUnion(syncedEpisodeUUIDs)

        // Include episode IDs from synced playlists so playlist-only episodes aren't pruned.
        var playlistEpisodeIDs = Set<UUID>()
        for playlist in playlists {
            guard let items = playlist["items"] as? [[String: Any]] else { continue }
            for item in items {
                guard item["kind"] as? String == "episode",
                      let episodeIdStr = item["episodeId"] as? String,
                      let episodeId = UUID(uuidString: episodeIdStr) else { continue }
                playlistEpisodeIDs.insert(episodeId)
            }
        }
        authoritativeIDs.formUnion(playlistEpisodeIDs)

        // Persist the episode subset (CL/On Deck entries that are actually episodes aren't
        // separable from audiobook CL entries here, but syncedEpisodeIds + playlist episodes
        // are always episodes; storage protection below unions this with CL/On Deck at read
        // time via the same authoritativeIDs shape) so updateStorageInfo() can protect exactly
        // this set between payloads instead of every episode file that happens to exist on disk.
        let authoritativeEpisodeIDs = syncedEpisodeUUIDs.union(playlistEpisodeIDs).union(clAndOnDeckIDs)
        UserDefaults.standard.set(
            authoritativeEpisodeIDs.map(\.uuidString),
            forKey: authoritativeEpisodeIdsKey
        )

        guard !authoritativeIDs.isEmpty else {
            Log.info("⌚ pruneStaleLocalFiles: empty authoritative list, skipping prune")
            return
        }

        // The disk scan below is the expensive part. Run it on a detached background task so the
        // WatchConnectivity reconnect message that triggers this prune never blocks the main thread
        // (the cause of the multi-second touch-unresponsiveness after the watch has been idle).
        // The prune *decisions and deletions* still run on the main actor afterward — they read
        // main-actor state (currentAudiobook, segmentManifests) and flow through the existing
        // serialized delete path — so integrity is unchanged: only where the scan runs moved.
        Task { [weak self] in
            let localAudio = await Task.detached(priority: .utility) {
                WatchViewModel.scanLocalAudioFilesForContinueListening()
            }.value
            await MainActor.run {
                self?.applyPrune(
                    localAudio: localAudio,
                    authoritativeIDs: authoritativeIDs,
                    payloadIncludesSyncedContent: payloadIncludesSyncedContent
                )
            }
        }
    }

    /// Applies prune decisions on the main actor from an already-computed (off-thread) disk scan.
    /// Deletion logic here is byte-for-byte the pre-refactor logic; only the scan moved off-thread.
    private func applyPrune(
        localAudio: (audiobookBytes: [UUID: Int64], episodeFileUpdatedAt: [UUID: Date]),
        authoritativeIDs: Set<UUID>,
        payloadIncludesSyncedContent: Bool
    ) {
        let now = Date().timeIntervalSince1970
        let graceCutoff = now - localFilePruneGracePeriod

        // --- Prune audiobooks ---
        for bookId in localAudio.audiobookBytes.keys {
            guard !authoritativeIDs.contains(bookId) else { continue }

            // Guard: currently loaded
            if let current = currentAudiobook, current.id == bookId { continue }

            // Guard: played within grace period
            let lastUpdated = UserDefaults.standard.double(forKey: "position_updated_\(bookId.uuidString)")
            if lastUpdated > graceCutoff { continue }

            // Defense in depth: never prune a book with a stored segment manifest unless this
            // payload affirmatively included the synced-content list (and the book isn't in it).
            if segmentManifests[bookId] != nil, !payloadIncludesSyncedContent {
                Log.info("⌚ pruneStaleLocalFiles: skipping book with segment manifest, payload had no syncedContent key: \(bookId.uuidString)")
                continue
            }

            Log.info("⌚ Pruning stale audiobook: \(bookId.uuidString)")
            deleteLocalAudiobook(id: bookId)
        }

        // --- Prune episodes ---
        for episodeId in localAudio.episodeFileUpdatedAt.keys {
            guard !authoritativeIDs.contains(episodeId) else { continue }

            // Guard: currently loaded
            if let current = currentEpisode, current.id == episodeId { continue }

            // Guard: played within grace period
            let lastUpdated = UserDefaults.standard.double(forKey: "episode_position_updated_\(episodeId.uuidString)")
            if lastUpdated > graceCutoff { continue }

            // Build a minimal WatchEpisode to pass to deleteLocalEpisode
            let meta = UserDefaults.standard.dictionary(forKey: "local_episode_meta_\(episodeId.uuidString)")
            let podcastIdString = meta?["podcastId"] as? String ?? ""
            let podcastId = UUID(uuidString: podcastIdString) ?? UUID()
            let episode = WatchEpisode(
                id: episodeId,
                podcastId: podcastId,
                title: meta?["title"] as? String ?? "",
                podcastTitle: meta?["podcastTitle"] as? String,
                duration: meta?["duration"] as? Double ?? 0,
                currentTime: UserDefaults.standard.double(forKey: "episode_position_\(episodeId.uuidString)"),
                artworkData: nil
            )
            Log.info("⌚ Pruning stale episode: \(episodeId.uuidString)")
            deleteLocalEpisode(episode)
        }

        updateStorageInfo()
    }

    /// Starts a downloaded audiobook on the Watch. `autoplay` also starts audio once the player is
    /// ready (used by the remote-play fallback, where the user already tapped Play).
    func playLocal(id: UUID, autoplay: Bool = false) -> Bool {
        audioManager.autoplayAfterNextLoadID = autoplay ? id : nil
        clearLocalSleepTimerForContentTransition(to: id)
        var dict: [String: Any] = ["id": id.uuidString]
        if let meta = UserDefaults.standard.dictionary(forKey: "local_meta_\(id.uuidString)") {
            dict["title"] = meta["title"]
            dict["author"] = meta["author"]
            dict["duration"] = meta["duration"]
        }
        // Prefer manifest segments; otherwise, infer from files
        var segDicts: [[String: Any]] = []
        if let segs = segmentManifests[id], !segs.isEmpty {
            segDicts = segs.map { s in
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
        } else if let snapshotSegments = WatchPersistenceManager.shared.loadSnapshot(id: id)?.segments,
                  !snapshotSegments.isEmpty {
            // The in-memory manifest cache is empty on a cold launch, but the persisted
            // snapshot holds the real segment identities from the last manifest the phone
            // sent. Prefer it over scanning files — it is the only local source with
            // authoritative ids.
            segDicts = snapshotSegments.map { s in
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
        } else {
            // Last resort: reconstruct from the files themselves, using the identity recorded
            // when each file was ingested.
            //
            // Never mint a fresh UUID for a segment here. Identity is what playback validates
            // against, so an invented id doesn't mean "unknown" — it means "guaranteed
            // mismatch", and every file on disk gets rejected. Omitting the id entirely is
            // safe by comparison: `segmentIdentityCheck` grandfathers a segment with no
            // recorded identity rather than treating absence as an affirmative mismatch.
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let urls = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
            let prefix = id.uuidString + "_segment_"
            let segFiles = urls.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension.lowercased() == "m4a" }
            for url in segFiles {
                let name = url.deletingPathExtension().lastPathComponent
                guard let idxStr = name.split(separator: "_").last, let idx = Int(idxStr) else { continue }
                let fileInfo = WatchStorageManager.shared.segmentFileInfo(audiobookId: id, segmentIndex: idx)
                var segment: [String: Any] = [
                    "segmentIndex": idx,
                    "title": "Segment \(idx + 1)",
                    "startTime": 0.0,
                    "duration": 0.0,
                    "fileSize": fileInfo?.size ?? 0,
                    "isChapterBased": false
                ]
                if let segmentId = fileInfo?.segmentId, !segmentId.isEmpty {
                    segment["id"] = segmentId
                }
                if let checksum = fileInfo?.checksum, !checksum.isEmpty {
                    segment["checksum"] = checksum
                }
                segDicts.append(segment)
            }
            segDicts.sort { (a, b) -> Bool in
                let ia = (a["segmentIndex"] as? Int) ?? 0
                let ib = (b["segmentIndex"] as? Int) ?? 0
                return ia < ib
            }
        }
        if !segDicts.isEmpty { dict["segments"] = segDicts }

        // Merge with any persisted snapshot data for offline chapters/bookmarks/artwork
        var book = WatchAudiobook(from: dict)
        if let snap = WatchPersistenceManager.shared.loadSnapshot(id: id) {
            book = WatchAudiobook(
                id: book.id,
                title: book.title ?? snap.title,
                author: book.author ?? snap.author,
                coverImageData: snap.artwork,
                duration: book.duration > 0 ? book.duration : snap.duration,
                chapters: snap.chapters.isEmpty ? book.chapters : snap.chapters,
                bookmarks: snap.bookmarks,
                segments: book.segments.isEmpty ? snap.segments : book.segments,
                dateAdded: snap.dateAdded,
                lastPlayedDate: snap.lastPlayedDate,
                hasSegments: nil,
                hasBookmarkPayload: snap.hasBookmarkPayload,
                isCompleted: snap.isCompleted
            )
        }

        // Set audiobook first to avoid duplicate load in setMode
        currentAudiobook = book
        clearPresentationStateForRemote()
        presentationState.lastActiveSource = .localAudiobook
        presentationState.contentTitle = book.title
        presentationState.contentID = book.id
        pruneSegmentManifestCache()
        
        // Newer-wins start position: when the iPhone's Continue Listening entry is newer than the
        // Watch's stored position, adopt it (same rule as episodes). It is also recorded as the last
        // known iPhone position, which is what both load paths below start from.
        let resolution = WatchEpisodePositionResolver.resolveAndPersistAudiobook(
            for: id,
            phoneEntries: loadIPhoneContinueListening()
        )
        if resolution.source == .phone {
            lastRemoteTimeByBook[id] = resolution.position
        }
        Log.audio("⌚ Audiobook start: \(resolution.summary(episodeId: id)) liveRemote=\(lastRemoteTimeByBook[id].map { String(Int($0)) } ?? "none")")

        // Start at the last known iPhone position if we have it
        let startAt = lastRemoteTimeByBook[id]
        
        if mode == .local {
            // Already in local mode, just load the audiobook
            audioManager.loadAudiobook(book, startAt: startAt)
        } else {
            // setMode will load the audiobook when switching to local
            setMode(.local)
        }

        return true
    }

    /// Starts a downloaded episode on the Watch. `sourceList` names the screen the tap came from
    /// (used only in logs). Every entry point goes through here, so the start position is resolved
    /// here too: the newer of the Watch's own position and the iPhone's (see `WatchEpisodePositionResolver`).
    func playLocalEpisode(episode: WatchEpisode, sourceList: String = "unknown") -> Bool {
        let shortId = episode.id.uuidString.prefix(8)
        clearLocalSleepTimerForContentTransition(to: episode.id)
        // Find the episode file on disk
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let files = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) else {
            Log.error("⌚ Tap did not start playback: cannot access storage (episode \(shortId), list=\(sourceList))")
            infoMessage = "Cannot access storage"
            scheduleInfoClear()
            return false
        }

        let prefix = "episode_\(episode.id.uuidString)"
        guard let episodeFile = files.first(where: { $0.lastPathComponent.hasPrefix(prefix) }) else {
            Log.error("⌚ Tap did not start playback: episode file not found (episode \(shortId), list=\(sourceList))")
            infoMessage = "Episode file not found"
            scheduleInfoClear()
            return false
        }

        // Newer-wins start position. When the phone wins its position is written to the Watch's keys,
        // which is where `WatchAudioManager.loadEpisode` reads the start position from.
        let resolution = WatchEpisodePositionResolver.resolveAndPersist(
            for: episode.id,
            phoneEntries: phoneEpisodePositionEntries()
        )
        Log.audio("⌚ Episode start (list=\(sourceList)): \(resolution.summary(episodeId: episode.id))")

        // Set up episode completion callbacks before loading
        audioManager.onEpisodeMarkedPlayed = { [weak self] episodeId, time in
            // Notify iPhone at 95% so it marks the episode played immediately.
            self?.notifyIPhoneEpisodePlayed(episodeId: episodeId, currentTime: time)
        }
        audioManager.onEpisodeCompleted = { [weak self] episodeId, time in
            // 100% reached: signal UI to pop the player.
            self?.resetLocalPlaybackStateAfterCompletion(clearEpisode: true)
            self?.clearLocalSleepTimer(resetSelection: true, restoreVolume: true)
            self?.episodePlaybackDidFinish.toggle()
        }
        audioManager.onEpisodePositionUpdate = { [weak self] episodeId, time in
            self?.notifyIPhoneEpisodePosition(episodeId: episodeId, currentTime: time)
        }

        // Switch UI context away from audiobook-specific state.
        currentAudiobook = nil
        currentChapterIndex = 0
        pruneSegmentManifestCache()

        // Track the currently playing episode
        currentEpisode = episode
        clearPresentationStateForRemote()
        presentationState.lastActiveSource = .localEpisode
        presentationState.contentTitle = episode.title
        presentationState.contentID = episode.id
        skipForwardInterval = 30.0
        skipBackwardInterval = 15.0

        // Load the episode via WatchAudioManager
        audioManager.loadEpisode(episode: episode, fileURL: episodeFile)

        // Switch to local mode for episode playback
        registerManualModeSelection(.local)
        if mode != .local {
            setMode(.local)
        }

        return true
    }

    func handleLocalAudiobookCompletion(audiobookId: UUID, finalTime: Double) {
        clearLocalSleepTimer(resetSelection: true, restoreVolume: true)
        let completionDate = Date()
        let persistedBook = WatchPersistenceManager.shared.loadSnapshot(id: audiobookId)
        let baseBook = currentAudiobook?.id == audiobookId ? currentAudiobook : persistedBook

        UserDefaults.standard.set(0.0, forKey: "position_\(audiobookId.uuidString)")
        UserDefaults.standard.set(completionDate.timeIntervalSince1970, forKey: "position_updated_\(audiobookId.uuidString)")
        UserDefaults.standard.set(true, forKey: "audiobook_completed_\(audiobookId.uuidString)")
        lastPersistedRemotePositionByBook[audiobookId] = 0

        if let book = baseBook {
            let completedBook = WatchAudiobook(
                id: book.id,
                title: book.title,
                author: book.author,
                coverImageData: book.artwork,
                duration: book.duration,
                chapters: book.chapters,
                bookmarks: book.bookmarks,
                segments: book.segments,
                dateAdded: book.dateAdded,
                lastPlayedDate: completionDate,
                hasSegments: nil,
                hasBookmarkPayload: book.hasBookmarkPayload,
                isCompleted: true
            )
            if currentAudiobook?.id == audiobookId {
                currentAudiobook = completedBook
            }
            persistWatchSnapshot(completedBook)
        }

        if currentAudiobook?.id == audiobookId {
            resetLocalPlaybackStateAfterCompletion(clearAudiobook: true)
        }

        audiobookPlaybackDidFinish.toggle()
    }

    func markLocalAudiobookPlayed(id audiobookId: UUID) {
        if currentAudiobook?.id == audiobookId {
            audioManager.pause()
        }
        handleLocalAudiobookCompletion(audiobookId: audiobookId, finalTime: duration)
        sendMarkPlayedRequest(
            contentID: audiobookId,
            contentType: "audiobook",
            allowBackgroundDelivery: true
        )
    }

    func markLocalEpisodePlayed(_ episode: WatchEpisode) {
        let timestamp = Date().timeIntervalSince1970

        if currentEpisode?.id == episode.id {
            clearLocalSleepTimer(resetSelection: true, restoreVolume: true)
            audioManager.pause()
            resetLocalPlaybackStateAfterCompletion(clearEpisode: true)
        }

        UserDefaults.standard.set(true, forKey: "episode_played_\(episode.id.uuidString)")
        UserDefaults.standard.set(0.0, forKey: "episode_position_\(episode.id.uuidString)")
        UserDefaults.standard.set(timestamp, forKey: "episode_position_updated_\(episode.id.uuidString)")
        refreshLocalEpisodes()

        sendMarkPlayedRequest(
            contentID: episode.id,
            contentType: "podcastEpisode",
            allowBackgroundDelivery: true
        )
    }

    /// Archives a locally-stored episode from the Watch's queue surfaces without marking it
    /// played. Uses a dedicated `episode_archived_` key rather than `episode_played_` so the
    /// episode keeps its unplayed status and listening position, mirroring
    /// `Episode.isArchivedFromOnDeck` on iPhone.
    func archiveLocalEpisode(_ episode: WatchEpisode) {
        UserDefaults.standard.set(true, forKey: "episode_archived_\(episode.id.uuidString)")
        refreshLocalEpisodes()

        sendRemoveFromQueueRequest(
            contentID: episode.id,
            contentType: "podcastEpisode",
            allowBackgroundDelivery: true
        )
    }

    /// Whether a locally-stored episode has been archived from the Watch's queue surfaces.
    func isLocalEpisodeArchived(_ episodeId: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: "episode_archived_\(episodeId.uuidString)")
    }

    func resetLocalPlaybackStateAfterCompletion(clearAudiobook: Bool = false, clearEpisode: Bool = false) {
        if clearAudiobook {
            currentAudiobook = nil
        }
        if clearEpisode {
            currentEpisode = nil
        }

        isPlaying = false
        progress = 0
        formattedTime = "0:00"
        duration = 0
        currentChapterIndex = 0
        skipForwardInterval = 15.0
        skipBackwardInterval = 15.0
        clearPresentationStateForLocal()
        updateDisplayTimerIfNeeded()
    }

    func notifyIPhoneEpisodePlayed(episodeId: UUID, currentTime: Double) {
        let message: [String: Any] = [
            "action": "episodePlayed",
            "episodeId": episodeId.uuidString,
            "currentTime": currentTime,
            "timestamp": Date().timeIntervalSince1970
        ]

        guard let session = session, session.activationState == .activated else { return }

        session.transferUserInfo(message)

        if session.isReachable {
            session.sendMessage(message, replyHandler: nil) { error in
                Log.error("⌚ Episode played sendMessage failed: \(error.localizedDescription)")
            }
        }
    }

    func sendMarkPlayedRequest(
        contentID: UUID,
        contentType: String,
        allowBackgroundDelivery: Bool,
        completion: ((Bool) -> Void)? = nil
    ) {
        let message: [String: Any] = [
            "action": "markPlayed",
            "contentId": contentID.uuidString,
            "contentType": contentType,
            "timestamp": Date().timeIntervalSince1970
        ]

        guard let session = session, session.activationState == .activated else {
            if allowBackgroundDelivery {
                enqueuePendingMessage(message)
            }
            completion?(false)
            return
        }

        if allowBackgroundDelivery {
            _ = session.transferUserInfo(message)
        }

        guard session.isReachable else {
            completion?(false)
            return
        }

        session.sendMessage(message, replyHandler: { reply in
            DispatchQueue.main.async {
                completion?((reply["status"] as? String) == "ok")
            }
        }) { error in
            Log.error("⌚ Mark Played sendMessage failed: \(error.localizedDescription)")
            DispatchQueue.main.async {
                completion?(false)
            }
        }
    }

    /// Asks iPhone to remove an item from the queue **without** marking it played.
    ///
    /// Mirrors `sendMarkPlayedRequest` exactly — same activation guard, background-delivery
    /// fallback, reachability check and `status == "ok"` reply contract — so both swipe
    /// actions behave identically when the phone is out of range.
    func sendRemoveFromQueueRequest(
        contentID: UUID,
        contentType: String,
        allowBackgroundDelivery: Bool,
        completion: ((Bool) -> Void)? = nil
    ) {
        let message: [String: Any] = [
            "action": "removeFromQueue",
            "contentId": contentID.uuidString,
            "contentType": contentType,
            "timestamp": Date().timeIntervalSince1970
        ]

        guard let session = session, session.activationState == .activated else {
            if allowBackgroundDelivery {
                enqueuePendingMessage(message)
            }
            completion?(false)
            return
        }

        if allowBackgroundDelivery {
            _ = session.transferUserInfo(message)
        }

        guard session.isReachable else {
            completion?(false)
            return
        }

        session.sendMessage(message, replyHandler: { reply in
            DispatchQueue.main.async {
                completion?((reply["status"] as? String) == "ok")
            }
        }) { error in
            Log.error("⌚ Remove from queue sendMessage failed: \(error.localizedDescription)")
            DispatchQueue.main.async {
                completion?(false)
            }
        }
    }

    func notifyIPhoneEpisodePosition(episodeId: UUID, currentTime: Double) {
        let message: [String: Any] = [
            "action": "updateEpisodePosition",
            "episodeId": episodeId.uuidString,
            "currentTime": currentTime,
            "timestamp": Date().timeIntervalSince1970
        ]

        guard let session = session, session.activationState == .activated else { return }

        _ = session.transferUserInfo(message)

        if session.isReachable {
            session.sendMessage(message, replyHandler: nil) { error in
                Log.error("⌚ Episode position sendMessage failed: \(error.localizedDescription)")
            }
        }
    }

    func scheduleInfoClear() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.infoMessage = nil
        }
    }

    func isAudiobookStorageFailure(reason: String?, error: String) -> Bool {
        if reason == WatchIngestFailureReason.insufficientStorage {
            return true
        }

        return error == WatchIngestFailureReason.insufficientStorageMessage
    }
    
    // MARK: - Transfer Progress Handling
    

}

/// A value inventory shared by every candidate in one recovery check.
struct WatchLocalDownloadInventory {
    var files: [String: Int64] = [:]
    var identities: [String: [String: String]] = [:]
    var audiobookIDs: Set<UUID> = []
    var episodeIDs: Set<UUID> = []
    var audiobookBytes: [UUID: Int64] = [:]
    var episodeFileUpdatedAt: [UUID: Date] = [:]
    var snapshots: [UUID: WatchAudiobook] = [:]

    private static let audioExtensions: Set<String> = ["m4a", "mp3", "mp4", "aac", "wav", "aiff", "caf"]

    static func scan(snapshotIDs: Set<UUID>) -> Self {
        var inventory = Self()
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .creationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: docs, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        )) ?? []
        for url in urls {
            let values = try? url.resourceValues(forKeys: keys)
            let size = Int64(values?.fileSize ?? 0)
            inventory.files[url.lastPathComponent] = size
            let base = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension.lowercased()
            if base.hasPrefix("episode_"), let id = UUID(uuidString: String(base.dropFirst(8))) {
                inventory.episodeIDs.insert(id)
                if audioExtensions.contains(ext) {
                    let date = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
                    inventory.episodeFileUpdatedAt[id] = max(inventory.episodeFileUpdatedAt[id] ?? .distantPast, date)
                }
            } else {
                let rawID = base.components(separatedBy: "_segment_")[0]
                guard let id = UUID(uuidString: rawID) else { continue }
                if ext == "m4a" { inventory.audiobookIDs.insert(id) }
                if audioExtensions.contains(ext) { inventory.audiobookBytes[id, default: 0] += size }
            }
        }
        inventory.identities = UserDefaults.standard.dictionary(forKey: "watch_file_identity") as? [String: [String: String]] ?? [:]
        for id in snapshotIDs.union(inventory.audiobookBytes.keys) {
            inventory.snapshots[id] = WatchPersistenceManager.shared.loadSnapshot(id: id)
        }
        return inventory
    }

    func hasPlayableAudiobook(id: UUID, segments: [WatchAudioSegment]) -> Bool {
        if (files["\(id.uuidString).m4a"] ?? 0) > 0 { return true }
        if !segments.isEmpty {
            return segments.contains { segment in
                let name = "\(id.uuidString)_segment_\(segment.segmentIndex).m4a"
                guard let size = files[name], size > 0 else { return false }
                let identity = identities[name]
                return WatchAudioManager.segmentIdentityCheck(
                    expected: segment, actualSegmentId: identity?["segmentId"],
                    actualChecksum: identity?["checksum"], actualFileSize: size
                ).isUsable
            }
        }
        return files.contains { name, size in
            let base = (name as NSString).deletingPathExtension
            return size > 0 && (name as NSString).pathExtension.lowercased() == "m4a"
                && base.hasPrefix("\(id.uuidString)_segment_")
                && Int(base.split(separator: "_").last ?? "") != nil
        }
    }

    func hasPlayableEpisode(id: UUID) -> Bool {
        files.contains { name, size in
            size > 0 && (name as NSString).deletingPathExtension == "episode_\(id.uuidString)"
                && Self.audioExtensions.contains((name as NSString).pathExtension.lowercased())
        }
    }
}
