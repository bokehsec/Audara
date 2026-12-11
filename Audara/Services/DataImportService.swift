//
//  DataImportService.swift
//  Audara
//
//  Parses JSON, builds Core Data graph on background context, handles merge logic.
//

import Foundation
import CoreData
import CryptoKit
import os

private let logImport = Logger(subsystem: "com.audara.app", category: "import")

@MainActor
final class DataImportService: ObservableObject {

    // MARK: - Published State

    @Published var isImporting = false
    @Published var preview: ImportPreview?
    @Published var result: ImportResult?
    @Published var errorMessage: String?

    // MARK: - Legacy Back-Compat State

    /// Pre-retirement On Deck opt-in signals extracted from the most-recent
    /// `parseData` call. Carries `includeInOnDeck`/`isOnDeckSuppressed`
    /// reads from older backups (schemaVersion ≤ 2) so the import path can
    /// fold those shows into the seeded `onDeck` smart playlist via the
    /// transitional `Podcast.includeInOnDeck` schema attribute (still on
    /// disk until the final schema-drop phase). `PodcastService`'s
    /// `harvestOnDeckPodcastIDs` reseed path picks the attribute up at
    /// the next latch-bumped seed.
    private var lastLegacyOnDeckSignals: LegacyOnDeckSignals = .empty

    // MARK: - Parse & Validate

    /// Parse a JSON file and return the export data, or throw.
    func parseFile(at url: URL) async throws -> AudaraExport {
        // Access security-scoped resource if needed
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        return try parseData(data)
    }

    func parseData(_ data: Data) throws -> AudaraExport {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let export: AudaraExport
        do {
            export = try decoder.decode(AudaraExport.self, from: data)
        } catch {
            throw DataImportError.invalidJSON(error.localizedDescription)
        }

        // Version check
        guard export.schemaVersion <= ExportSchema.currentVersion else {
            throw DataImportError.unsupportedVersion(
                "This export was created by a newer version of Audara (schema v\(export.schemaVersion)). " +
                "Please update the app to import this file."
            )
        }

        guard export.schemaVersion >= 1 else {
            throw DataImportError.unsupportedVersion("Unrecognized export format.")
        }

        // Extract pre-retirement On Deck opt-in signals from older backups
        // (schemaVersion ≤ 2). Newer backups (v3+) carry no such fields, so
        // the envelope decoder returns `.empty`. This is best-effort: any
        // failure yields `.empty` and the import proceeds without back-compat.
        lastLegacyOnDeckSignals = LegacyOnDeckSignalsEnvelope.decode(from: data)

        // Checksum validation. Only enforced for the current schema version —
        // older backups (v1, v2) were authored with the pre-retirement export
        // shape (additional On Deck fields); re-encoding them through the
        // current shape yields a different checksum, so enforcing here would
        // reject every legacy backup. Newer-than-current versions are already
        // rejected above.
        if export.schemaVersion == ExportSchema.currentVersion,
           let declaredChecksum = export.checksum {
            var exportForValidation = export
            exportForValidation.checksum = nil
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = ExportSchema.jsonEncodingFormatting
            let dataToValidate = try encoder.encode(exportForValidation)
            let computed = SHA256.hash(data: dataToValidate)
                .compactMap { String(format: "%02x", $0) }
                .joined()
            guard computed == declaredChecksum else {
                throw DataImportError.checksumMismatch
            }
        }

        return export
    }

    // MARK: - Dry-Run Preview

    func generatePreview(for export: AudaraExport) async throws -> ImportPreview {
        try await PersistenceController.shared.performBackgroundTask(name: "import-preview") { context in
            var newPodcasts = 0
            var mergedPodcasts = 0
            var newEpisodes = 0
            var mergedEpisodes = 0
            var newAudiobooks = 0
            var matchedAudiobooks = 0

            // Podcasts
            if let podcasts = export.podcasts {
                for ep in podcasts {
                    let existing = try self.findPodcast(feedURL: ep.feedURL, in: context)
                    if existing != nil {
                        mergedPodcasts += 1
                    } else {
                        newPodcasts += 1
                    }
                    // Episode counting handled below
                }
            }

            // Audiobooks
            var audiobookPreviews: [AudiobookMatchPreview] = []
            if let audiobooks = export.audiobooks {
                for ab in audiobooks {
                    let match = try self.matchAudiobook(ab, in: context)
                    if match != nil {
                        matchedAudiobooks += 1
                        audiobookPreviews.append(AudiobookMatchPreview(
                            title: ab.title,
                            author: ab.author,
                            matched: true,
                            matchMethod: "id/filename"
                        ))
                    } else {
                        newAudiobooks += 1
                        audiobookPreviews.append(AudiobookMatchPreview(
                            title: ab.title,
                            author: ab.author,
                            matched: false,
                            matchMethod: nil
                        ))
                    }
                }
            }

            let preferenceCount = export.preferences?.count ?? 0
            let playlistCount = export.playlists?.count ?? 0

            return ImportPreview(
                newPodcastCount: newPodcasts,
                mergedPodcastCount: mergedPodcasts,
                newEpisodeCount: newEpisodes,
                mergedEpisodeCount: mergedEpisodes,
                newAudiobookCount: newAudiobooks,
                matchedAudiobookCount: matchedAudiobooks,
                preferenceCount: preferenceCount,
                playlistCount: playlistCount,
                audiobookPreviews: audiobookPreviews
            )
        }
    }

    // MARK: - Full Import

    func importData(_ export: AudaraExport) async throws -> ImportResult {
        isImporting = true
        defer { isImporting = false }

        // Preferences are separated from Core Data for atomicity:
        // they are only applied after the background save succeeds.
        var preferencesApplied = 0

        let result = try await PersistenceController.shared.performBackgroundTask(name: "import") { [weak self] context in
            guard let self else { throw DataImportError.cancelled }

            var podcastsImported = 0
            var podcastsMerged = 0
            var episodesImported = 0
            var episodesMerged = 0
            var audiobooksImported = 0
            var audiobooksMatched = 0
            var playlistsImported = 0
            var playlistItemsSkipped = 0

            // Podcasts
            if let podcasts = export.podcasts {
                for exportedPod in podcasts {
                    let existing = try self.findPodcast(feedURL: exportedPod.feedURL, in: context)
                    if let existing = existing {
                        podcastsMerged += 1
                        let (newEp, mergedEp) = try self.mergePodcastEpisodes(
                            exportedPod: exportedPod,
                            into: existing,
                            context: context
                        )
                        episodesImported += newEp
                        episodesMerged += mergedEp
                    } else {
                        try self.insertPodcast(exportedPod, context: context)
                        podcastsImported += 1
                        episodesImported += exportedPod.episodes.count
                    }
                }
            }

            // Audiobooks
            if let audiobooks = export.audiobooks {
                for exportedAB in audiobooks {
                    let existing = try self.matchAudiobook(exportedAB, in: context)
                    if let existing = existing {
                        audiobooksMatched += 1
                        try self.mergeAudiobook(exportedAB, into: existing, context: context)
                    } else {
                        try self.insertAudiobook(exportedAB, context: context)
                        audiobooksImported += 1
                    }
                }
            }

            if let playlists = export.playlists {
                for exportedPlaylist in playlists {
                    let skipped = try self.insertPlaylist(exportedPlaylist, context: context)
                    playlistsImported += 1
                    playlistItemsSkipped += skipped
                }
            }

            try context.save()

            let pendingCount = try self.countPendingAudiobooks(in: context)

            // Tuple return — preferencesApplied is set outside the background task
            return (
                podcastsImported: podcastsImported,
                podcastsMerged: podcastsMerged,
                episodesImported: episodesImported,
                episodesMerged: episodesMerged,
                audiobooksImported: audiobooksImported,
                audiobooksMatched: audiobooksMatched,
                playlistsImported: playlistsImported,
                playlistItemsSkipped: playlistItemsSkipped,
                pendingAudiobooks: pendingCount
            )
        }

        // Apply preferences only after Core Data save succeeded
        if let prefs = export.preferences {
            let defaults = UserDefaults.standard
            for (key, value) in prefs {
                guard !ExportDenylist.isExcluded(key: key) else { continue }
                value.apply(to: defaults, forKey: key)
                preferencesApplied += 1
            }
        }

        let finalResult = ImportResult(
            podcastsImported: result.podcastsImported,
            podcastsMerged: result.podcastsMerged,
            episodesImported: result.episodesImported,
            episodesMerged: result.episodesMerged,
            audiobooksImported: result.audiobooksImported,
            audiobooksMatched: result.audiobooksMatched,
            preferencesApplied: preferencesApplied,
            pendingAudiobooks: result.pendingAudiobooks,
            playlistsImported: result.playlistsImported,
            playlistItemsSkipped: result.playlistItemsSkipped
        )

        await refreshImportedPodcasts(feedURLs: export.podcasts?.map(\.feedURL) ?? [])

        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.dataImport)
        self.result = finalResult
        return finalResult
    }

    private func refreshImportedPodcasts(feedURLs: [String]) async {
        guard !feedURLs.isEmpty else { return }

        // Best-effort post-import reconciliation:
        // import success should not turn into failure because a feed refresh later errors.
        let uniqueFeedURLs = Array(Set(feedURLs)).sorted()
        let context = PersistenceController.shared.viewContext
        let podcastService = PodcastService(persistenceController: .shared)

        for feedURL in uniqueFeedURLs {
            do {
                if let podcast = try findPodcast(feedURL: feedURL, in: context) {
                    _ = try await podcastService.refreshPodcast(podcast, autoDownload: false, trigger: .manual)
                }
            } catch {
                logImport.error("Post-import podcast refresh failed for \(feedURL, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Pending Audiobook Queries

    static func fetchPendingAudiobooks(in context: NSManagedObjectContext) throws -> [Audiobook] {
        let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        request.predicate = NSPredicate(format: "fileURL.scheme == %@", ExportSchema.pendingURIScheme)
        return try context.fetch(request)
    }

    // MARK: - Private: Podcast Import

    private func findPodcast(feedURL: String, in context: NSManagedObjectContext) throws -> Podcast? {
        let request: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        request.predicate = NSPredicate(format: "feedURL == %@", feedURL)
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    private func insertPodcast(_ exported: ExportedPodcast, context: NSManagedObjectContext) throws {
        let podcast = Podcast(context: context)
        podcast.id = exported.id
        podcast.feedURL = exported.feedURL
        podcast.title = exported.title
        podcast.author = exported.author
        podcast.setValue(exported.description, forKey: "desc")
        podcast.language = exported.language
        podcast.category = exported.category
        podcast.showType = exported.showType
        podcast.refreshInterval = exported.refreshInterval
        podcast.autoDownload = exported.autoDownload
        podcast.syncToWatch = exported.syncToWatch
        podcast.customSpeed = exported.customSpeed
        podcast.retentionPolicy = exported.retentionPolicy
        podcast.notificationsEnabled = exported.notificationsEnabled
        podcast.subscribed = Date() // Mark as subscribed now

        // Back-compat fold (plan §9): pre-retirement backups (schemaVersion ≤ 2)
        // carried `Podcast.includeInOnDeck` and `Podcast.isOnDeckSuppressed`
        // as user-facing opt-ins. The transitional schema attributes survive
        // Phase 9 (removed in the final schema-drop phase), so mirror the
        // legacy signals onto the imported Podcast now. The existing
        // `PodcastService.harvestOnDeckPodcastIDs` reseed path folds these
        // into the seeded `onDeck` smart playlist's `selectedPodcastIDs`
        // at the next latch-bumped seed. Newer (v3+) backups carry no such
        // fields; `lastLegacyOnDeckSignals` is `.empty` for them.
        if lastLegacyOnDeckSignals.podcastFeedURLsOptedIn.contains(exported.feedURL) {
            podcast.includeInOnDeck = true
        }
        if lastLegacyOnDeckSignals.podcastFeedURLsSuppressed.contains(exported.feedURL) {
            podcast.isOnDeckSuppressed = true
        }

        // Episodes
        for exportedEp in exported.episodes {
            let episode = try insertEpisode(exportedEp, podcast: podcast, context: context)
            // Bookmarks
            for exportedBm in exportedEp.bookmarks {
                insertBookmark(exportedBm, episode: episode, context: context)
            }
        }
    }

    private func insertEpisode(_ exported: ExportedEpisode, podcast: Podcast, context: NSManagedObjectContext) throws -> Episode {
        let episode = Episode(context: context)
        episode.id = exported.id
        episode.guid = exported.guid
        episode.title = exported.title
        episode.setValue(exported.description, forKey: "desc")
        episode.pubDate = exported.pubDate
        episode.duration = exported.duration
        episode.enclosureURL = exported.enclosureURL
        episode.enclosureType = exported.enclosureType
        episode.enclosureLength = exported.enclosureLength
        if let sn = exported.seasonNumber { episode.seasonNumber = NSNumber(value: sn) }
        if let en = exported.episodeNumber { episode.episodeNumber = NSNumber(value: en) }
        episode.currentTime = exported.currentTime
        episode.isPlayed = exported.isPlayed
        episode.isNew = exported.isNew
        episode.isFavorite = exported.isFavorite
        episode.playedDate = exported.playedDate
        episode.dateAdded = exported.dateAdded
        episode.chapterMarkers = exported.chapterMarkers
        episode.podcast = podcast

        // Watch sync state
        if exported.shouldSyncToWatch {
            let syncState = EpisodeWatchSyncState(context: context)
            syncState.shouldSync = true
            syncState.state = "idle"
            syncState.updatedAt = Date()
            syncState.episode = episode
        }

        return episode
    }

    private func insertBookmark(_ exported: ExportedBookmark, episode: Episode, context: NSManagedObjectContext) {
        let bookmark = Bookmark(context: context)
        bookmark.id = exported.id
        bookmark.title = exported.title
        bookmark.position = exported.position
        bookmark.note = exported.note
        bookmark.createdDate = exported.createdDate
        bookmark.episode = episode
    }

    private func insertBookmark(_ exported: ExportedBookmark, audiobook: Audiobook, context: NSManagedObjectContext) {
        let bookmark = Bookmark(context: context)
        bookmark.id = exported.id
        bookmark.title = exported.title
        bookmark.position = exported.position
        bookmark.note = exported.note
        bookmark.createdDate = exported.createdDate
        bookmark.audiobook = audiobook
    }

    private func findEpisode(guid: String, in podcast: Podcast, context: NSManagedObjectContext) -> Episode? {
        guard let episodes = podcast.episodes as? Set<Episode> else { return nil }
        return episodes.first { $0.guid == guid }
    }

    private func findPodcast(id: UUID?, feedURL: String?, in context: NSManagedObjectContext) throws -> Podcast? {
        if let id {
            let request: NSFetchRequest<Podcast> = Podcast.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id as NSUUID)
            request.fetchLimit = 1
            if let match = try context.fetch(request).first {
                return match
            }
        }
        if let feedURL, !feedURL.isEmpty {
            return try findPodcast(feedURL: feedURL, in: context)
        }
        return nil
    }

    private func findEpisode(id: UUID?, podcastId: UUID?, guid: String?, feedURL: String?, in context: NSManagedObjectContext) throws -> Episode? {
        if let id {
            let request: NSFetchRequest<Episode> = Episode.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id as NSUUID)
            request.fetchLimit = 1
            if let match = try context.fetch(request).first {
                return match
            }
        }
        guard let guid, !guid.isEmpty,
              let podcast = try findPodcast(id: podcastId, feedURL: feedURL, in: context) else {
            return nil
        }
        return findEpisode(guid: guid, in: podcast, context: context)
    }

    private func insertPlaylist(_ exported: ExportedPlaylist, context: NSManagedObjectContext) throws -> Int {
        let playlist = Playlist(context: context)
        playlist.id = exported.id
        playlist.title = exported.title
        playlist.createdAt = exported.createdAt
        playlist.updatedAt = exported.updatedAt
        playlist.syncToWatch = exported.syncToWatch

        var skipped = 0
        for exportedItem in exported.items.sorted(by: { $0.sortOrder < $1.sortOrder }) {
            let item = PlaylistItem(context: context)
            item.id = exportedItem.id
            item.sortOrder = exportedItem.sortOrder
            item.addedAt = exportedItem.addedAt
            item.playlist = playlist

            switch exportedItem.kind {
            case .episode:
                item.episode = try findEpisode(
                    id: exportedItem.episodeId,
                    podcastId: exportedItem.podcastId,
                    guid: exportedItem.episodeGuid,
                    feedURL: exportedItem.feedURL,
                    in: context
                )
            case .show:
                item.podcast = try findPodcast(id: exportedItem.podcastId, feedURL: exportedItem.feedURL, in: context)
            }

            if item.resolvedKind == .invalid {
                context.delete(item)
                skipped += 1
            }
        }

        return skipped
    }

    private func mergePodcastEpisodes(exportedPod: ExportedPodcast, into existing: Podcast, context: NSManagedObjectContext) throws -> (new: Int, merged: Int) {
        var newCount = 0
        var mergedCount = 0

        // Import podcast-level preferences only if existing is at default
        // (per plan: "Import values only if the existing is still at default")
        // For v1, we skip podcast-level pref merging — episodes are the main value

        // Back-compat fold (plan §9): mirror pre-retirement On Deck opt-in
        // signals onto the merged Podcast. Idempotent — only sets to `true`,
        // never clears, so an explicit opt-out on the existing record wins.
        // The transitional schema attribute survives Phase 9; the
        // `harvestOnDeckPodcastIDs` reseed path folds these into the seeded
        // `onDeck` smart playlist's `selectedPodcastIDs` at the next
        // latch-bumped seed.
        if lastLegacyOnDeckSignals.podcastFeedURLsOptedIn.contains(exportedPod.feedURL) {
            existing.includeInOnDeck = true
        }
        if lastLegacyOnDeckSignals.podcastFeedURLsSuppressed.contains(exportedPod.feedURL) {
            existing.isOnDeckSuppressed = true
        }

        for exportedEp in exportedPod.episodes {
            if let existingEp = findEpisode(guid: exportedEp.guid, in: existing, context: context) {
                // Merge episode
                mergeEpisode(exportedEp, into: existingEp, context: context)
                mergedCount += 1
            } else {
                // New episode
                let episode = try insertEpisode(exportedEp, podcast: existing, context: context)
                for exportedBm in exportedEp.bookmarks {
                    insertBookmark(exportedBm, episode: episode, context: context)
                }
                newCount += 1
            }
        }

        return (newCount, mergedCount)
    }

    private func mergeEpisode(_ exported: ExportedEpisode, into existing: Episode, context: NSManagedObjectContext) {
        let existingPlayedBeforeMerge = existing.playedDate
        // Conflict resolution: last-played-date wins, max position as tiebreaker
        if let existingPlayed = existing.playedDate,
           let importedPlayed = exported.playedDate {
            if importedPlayed > existingPlayed {
                existing.currentTime = exported.currentTime
                existing.playedDate = importedPlayed
            } else if existingPlayed > importedPlayed {
                // Keep existing
            } else {
                // Same date — use furthest position
                existing.currentTime = max(existing.currentTime, exported.currentTime)
            }
        } else if exported.playedDate != nil && existing.playedDate == nil {
            existing.currentTime = exported.currentTime
            existing.playedDate = exported.playedDate
        } else if existing.playedDate == nil && exported.playedDate == nil {
            existing.currentTime = max(existing.currentTime, exported.currentTime)
        }

        // Completion follows the side that was listened to more recently, so a
        // restored backup cannot re-finish an episode restarted since it was made.
        existing.isPlayed = Self.resolvedFinished(
            existing: existing.isPlayed, imported: exported.isPlayed,
            existingDate: existingPlayedBeforeMerge, importedDate: exported.playedDate
        )

        // Favorite: true absorbs
        if exported.isFavorite { existing.isFavorite = true }

        // Bookmarks: union by position within 2 seconds
        mergeBookmarks(exported.bookmarks, into: existing, context: context)
    }

    private func mergeBookmarks(_ exported: [ExportedBookmark], into episode: Episode, context: NSManagedObjectContext) {
        guard let existingBookmarks = episode.bookmarks as? Set<Bookmark> else {
            // No existing — insert all
            for bm in exported { insertBookmark(bm, episode: episode, context: context) }
            return
        }

        for exportedBm in exported {
            if let nearbyExisting = existingBookmarks.first(where: { abs($0.position - exportedBm.position) < 2.0 }) {
                // Collision — resolve notes: prefer longer or non-nil imported note
                let existingNote = nearbyExisting.note
                let importedNote = exportedBm.note
                if importedNote != nil && existingNote == nil {
                    nearbyExisting.note = importedNote
                } else if let existingNote, let importedNote, importedNote.count > existingNote.count {
                    nearbyExisting.note = importedNote
                }
            } else {
                insertBookmark(exportedBm, episode: episode, context: context)
            }
        }
    }

    private func mergeBookmarks(_ exported: [ExportedBookmark], into audiobook: Audiobook, context: NSManagedObjectContext) {
        guard let existingBookmarks = audiobook.bookmarks as? Set<Bookmark> else {
            for bm in exported { insertBookmark(bm, audiobook: audiobook, context: context) }
            return
        }

        for exportedBm in exported {
            if let nearbyExisting = existingBookmarks.first(where: { abs($0.position - exportedBm.position) < 2.0 }) {
                // Collision — resolve notes: prefer longer or non-nil imported note
                let existingNote = nearbyExisting.note
                let importedNote = exportedBm.note
                if importedNote != nil && existingNote == nil {
                    nearbyExisting.note = importedNote
                } else if let existingNote, let importedNote, importedNote.count > existingNote.count {
                    nearbyExisting.note = importedNote
                }
            } else {
                insertBookmark(exportedBm, audiobook: audiobook, context: context)
            }
        }
    }

    // MARK: - Private: Audiobook Import

    private func matchAudiobook(_ exported: ExportedAudiobook, in context: NSManagedObjectContext) throws -> Audiobook? {
        let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        request.fetchLimit = 1

        // 1. Exact ID match
        request.predicate = NSPredicate(format: "id == %@", exported.id as NSUUID)
        if let match = try context.fetch(request).first {
            // Don't match against pending audiobooks from previous imports
            if match.fileURL?.scheme != ExportSchema.pendingURIScheme {
                return match
            }
        }

        // 2. Exact filename match
        request.predicate = NSPredicate(format: "fileURL.lastPathComponent == %@", exported.filename)
        if let match = try context.fetch(request).first {
            if match.fileURL?.scheme != ExportSchema.pendingURIScheme {
                return match
            }
        }

        // 3. Title + author equality match (case-insensitive)
        if let author = exported.author {
            request.predicate = NSPredicate(
                format: "title ==[cd] %@ AND author ==[cd] %@",
                exported.title, author
            )
        } else {
            request.predicate = NSPredicate(format: "title ==[cd] %@", exported.title)
        }
        if let match = try context.fetch(request).first { return match }

        return nil
    }

    private func insertAudiobook(_ exported: ExportedAudiobook, context: NSManagedObjectContext) throws {
        let audiobook = Audiobook(context: context)
        audiobook.id = exported.id
        audiobook.title = exported.title
        audiobook.author = exported.author
        audiobook.setValue(exported.description, forKey: "desc")
        audiobook.duration = exported.duration
        audiobook.currentTime = exported.currentTime
        audiobook.isCompleted = exported.isCompleted
        audiobook.lastPlayedDate = exported.lastPlayedDate
        audiobook.dateAdded = exported.dateAdded
        audiobook.localMirrorRelativePath = exported.localMirrorRelativePath
        if let customSpeed = exported.customSpeed { audiobook.customSpeed = customSpeed }

        // Placeholder URI
        let encodedFilename = exported.filename.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? exported.filename
        audiobook.fileURL = URL(string: "\(ExportSchema.pendingURIScheme)://import/\(encodedFilename)")

        // Chapters
        for exportedCh in exported.chapters {
            let chapter = Chapter(context: context)
            chapter.id = exportedCh.id
            chapter.title = exportedCh.title
            chapter.startTime = exportedCh.startTime
            chapter.duration = exportedCh.duration
            chapter.audiobook = audiobook
        }

        // Bookmarks
        for exportedBm in exported.bookmarks {
            insertBookmark(exportedBm, audiobook: audiobook, context: context)
        }

        // Source parts (also with placeholder URIs)
        for exportedPart in exported.sourceParts {
            let part = AudiobookSourcePart(context: context)
            part.id = exportedPart.id
            part.partIndex = exportedPart.partIndex
            part.title = exportedPart.title
            part.startTime = exportedPart.startTime
            part.duration = exportedPart.duration
            part.fileSize = exportedPart.fileSize

            let partFilename = exportedPart.filename.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? exportedPart.filename
            part.fileURL = URL(string: "\(ExportSchema.pendingURIScheme)://import/\(partFilename)")

            part.audiobook = audiobook
        }

        // Watch sync — force false until resolved
        if exported.shouldSyncToWatch {
            // Don't sync pending audiobooks
            logImport.info("Skipping watch sync for pending audiobook '\(exported.title)'")
        }
    }

    /// Finished state when a backup is merged into an item already on this device.
    /// - Newer last-listened date wins (the backup's state only if it was listened to later).
    /// - Same date, or only this device has a date: this device's state stands, because
    ///   Mark Finished / Mark Unfinished don't change the date, so a mark made after the
    ///   backup would otherwise be undone.
    /// - Only the backup has a date: the backup's state.
    /// - Neither has a date (never played anywhere): finished on either side counts.
    nonisolated static func resolvedFinished(existing: Bool, imported: Bool,
                                             existingDate: Date?, importedDate: Date?) -> Bool {
        switch (existingDate, importedDate) {
        case let (e?, i?): return i > e ? imported : existing
        case (nil, _?): return imported
        case (_?, nil): return existing
        case (nil, nil): return existing || imported
        }
    }

    private func mergeAudiobook(_ exported: ExportedAudiobook, into existing: Audiobook, context: NSManagedObjectContext) throws {
        let existingPlayedBeforeMerge = existing.lastPlayedDate
        // Playback position conflict resolution
        if let existingPlayed = existing.lastPlayedDate,
           let importedPlayed = exported.lastPlayedDate {
            if importedPlayed > existingPlayed {
                existing.currentTime = exported.currentTime
                existing.lastPlayedDate = importedPlayed
            } else if existingPlayed > importedPlayed {
                // Keep existing
            } else {
                existing.currentTime = max(existing.currentTime, exported.currentTime)
            }
        } else if exported.lastPlayedDate != nil && existing.lastPlayedDate == nil {
            existing.currentTime = exported.currentTime
            existing.lastPlayedDate = exported.lastPlayedDate
        }

        // Completion follows the side that was listened to more recently (see resolvedFinished).
        existing.isCompleted = Self.resolvedFinished(
            existing: existing.isCompleted, imported: exported.isCompleted,
            existingDate: existingPlayedBeforeMerge, importedDate: exported.lastPlayedDate
        )

        // Duration: use the larger value
        existing.duration = max(existing.duration, exported.duration)

        // Bookmarks: union
        mergeBookmarks(exported.bookmarks, into: existing, context: context)

        // Chapters: if existing has none, import them
        if (existing.chapters as? Set<Chapter>)?.isEmpty ?? true {
            for exportedCh in exported.chapters {
                let chapter = Chapter(context: context)
                chapter.id = exportedCh.id
                chapter.title = exportedCh.title
                chapter.startTime = exportedCh.startTime
                chapter.duration = exportedCh.duration
                chapter.audiobook = existing
            }
        }
    }

    // MARK: - Private: Utilities

    private func countPendingAudiobooks(in context: NSManagedObjectContext) throws -> Int {
        let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        request.predicate = NSPredicate(format: "fileURL.scheme == %@", ExportSchema.pendingURIScheme)
        return try context.count(for: request)
    }
}

// MARK: - Errors

enum DataImportError: LocalizedError {
    case invalidJSON(String)
    case unsupportedVersion(String)
    case checksumMismatch
    case cancelled
    case coreDataError(String)

    var errorDescription: String? {
        switch self {
        case .invalidJSON(let detail):
            return "The file is not a valid Audara export: \(detail)"
        case .unsupportedVersion(let message):
            return message
        case .checksumMismatch:
            return "The export file is corrupted or has been modified. Please try exporting again."
        case .cancelled:
            return "Import was cancelled."
        case .coreDataError(let detail):
            return "Import failed: \(detail)"
        }
    }
}
