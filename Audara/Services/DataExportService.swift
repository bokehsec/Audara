//
//  DataExportService.swift
//  Audara
//
//  Reads Core Data + UserDefaults, builds export structs, encodes JSON.
//

import Foundation
import CoreData
import CryptoKit
import os

private let logExport = Logger(subsystem: "com.audara.app", category: "export")

enum DataExportService {

    // MARK: - Public API

    /// Export library data to a temporary JSON file.
    /// Returns the URL of the temp file, or throws on error.
    static func exportToFile() async throws -> URL {
        let export = try await buildExport()

        // Guard: reject empty libraries
        let hasAudiobooks = (export.audiobooks?.isEmpty == false)
        let hasPodcasts = (export.podcasts?.isEmpty == false)
        let hasPlaylists = (export.playlists?.isEmpty == false)
        let hasPrefs = (export.preferences?.isEmpty == false)
        guard hasAudiobooks || hasPodcasts || hasPlaylists || hasPrefs else {
            throw ExportError.emptyLibrary
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = ExportSchema.jsonEncodingFormatting

        // Encode without checksum first
        var exportForChecksum = export
        exportForChecksum.checksum = nil
        let dataWithoutChecksum = try encoder.encode(exportForChecksum)

        // Compute SHA-256 checksum
        let checksum = SHA256.hash(data: dataWithoutChecksum)
            .compactMap { String(format: "%02x", $0) }
            .joined()

        // Re-encode with checksum
        exportForChecksum.checksum = checksum
        let finalData = try encoder.encode(exportForChecksum)

        // Write to temp file
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withFullDate]
        let dateStr = dateFormatter.string(from: export.exportDate)
        let filename = "Audara_Export_\(dateStr).json"

        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent(filename)
        try finalData.write(to: fileURL, options: .atomic)

        logExport.info("Export written to \(fileURL.lastPathComponent), \(finalData.count) bytes")
        return fileURL
    }

    /// Builds the export payload without writing it anywhere.
    ///
    /// Used by `ICloudBackupService`, which needs the structured export to
    /// derive both the library JSON and the OPML, and applies its own
    /// emptiness check. `exportToFile()` remains the path for user-initiated
    /// share-sheet exports.
    static func buildExportForBackup() async throws -> AudaraExport {
        try await buildExport()
    }

    /// Export just the podcast subscriptions as a portable OPML file.
    ///
    /// Reuses the same export pipeline and `OPMLWriter` the iCloud backup
    /// writes, so the shared file is byte-identical to the one in `Backups/`.
    /// Returns the URL of a temp file, for handing to a share sheet.
    static func exportSubscriptionsOPMLToFile() async throws -> URL {
        let export = try await buildExport()
        let podcasts = export.podcasts ?? []

        // Distinct from `emptyLibrary`: an audiobooks-only library is a
        // perfectly valid library, just not one with anything to put in OPML.
        guard !podcasts.isEmpty else {
            throw ExportError.noSubscriptions
        }

        let opmlData = OPMLWriter.makeOPMLData(
            podcasts: podcasts,
            dateCreated: export.exportDate
        )

        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withFullDate]
        let dateStr = dateFormatter.string(from: export.exportDate)
        let filename = "Audara_Subscriptions_\(dateStr).opml"

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(filename)
        try opmlData.write(to: fileURL, options: .atomic)

        logExport.info("OPML export written to \(fileURL.lastPathComponent), \(opmlData.count) bytes, \(podcasts.count) subscriptions")
        return fileURL
    }

    // MARK: - Internals

    private static func buildExport() async throws -> AudaraExport {
        let preferences = readPreferences()

        return try await PersistenceController.shared.performBackgroundTask(name: "export") { context in
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"

            return AudaraExport(
                schemaVersion: ExportSchema.currentVersion,
                exportDate: Date(),
                appVersion: appVersion,
                checksum: nil,
                preferences: preferences,
                audiobooks: try readAudiobooks(from: context),
                podcasts: try readPodcasts(from: context),
                playlists: try readPlaylists(from: context)
            )
        }
    }

    // MARK: Preferences

    private static func readPreferences() -> [String: ExportPreferenceValue] {
        let defaults = UserDefaults.standard
        var result: [String: ExportPreferenceValue] = [:]

        for (key, value) in defaults.dictionaryRepresentation() {
            guard !ExportDenylist.isExcluded(key: key) else { continue }
            // Skip keys that look like library-search or transient UI state
            if key.hasPrefix("NS") || key.hasPrefix("Apple") || key.hasPrefix("com.apple") { continue }
            if key.hasPrefix("IDE") || key.hasPrefix("Xcode") { continue }

            if let v = value as? String {
                result[key] = .string(v)
            } else if let v = value as? Bool {
                result[key] = .bool(v)
            } else if let v = value as? Int {
                result[key] = .int(v)
            } else if let v = value as? Double {
                result[key] = .double(v)
            }
            // Skip unsupported types (Data, Date, Array, Dict — rare in our prefs)
        }
        return result
    }

    // MARK: Audiobooks

    private static func readAudiobooks(from context: NSManagedObjectContext) throws -> [ExportedAudiobook] {
        let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(keyPath: \Audiobook.dateAdded, ascending: true)]
        let audiobooks = try context.fetch(request)

        return audiobooks.compactMap { ab -> ExportedAudiobook? in
            guard let id = ab.id,
                  let title = ab.title else { return nil }

            let filename: String
            if let fileURL = ab.fileURL {
                filename = fileURL.lastPathComponent
            } else {
                return nil // Can't export without a filename reference
            }

            let shouldSync = ab.watchSyncState?.shouldSync ?? false

            return ExportedAudiobook(
                id: id,
                title: title,
                author: ab.author,
                description: ab.value(forKey: "desc") as? String,
                filename: filename,
                duration: ab.duration,
                currentTime: ab.currentTime,
                isCompleted: ab.isCompleted,
                lastPlayedDate: ab.lastPlayedDate,
                dateAdded: ab.dateAdded ?? Date(),
                localMirrorRelativePath: ab.localMirrorRelativePath,
                shouldSyncToWatch: shouldSync,
                customSpeed: ab.customSpeed,
                chapters: readChapters(from: ab),
                bookmarks: readBookmarks(parent: ab),
                sourceParts: readSourceParts(from: ab)
            )
        }
    }

    private static func readChapters(from audiobook: Audiobook) -> [ExportedChapter] {
        guard let chapters = audiobook.chapters as? Set<Chapter> else { return [] }
        return chapters.compactMap { ch -> ExportedChapter? in
            guard let id = ch.id, let title = ch.title else { return nil }
            return ExportedChapter(id: id, title: title, startTime: ch.startTime, duration: ch.duration)
        }.sorted { $0.startTime < $1.startTime }
    }

    private static func readBookmarks(parent: Any) -> [ExportedBookmark] {
        var bookmarks: [Bookmark] = []
        if let ab = parent as? Audiobook, let set = ab.bookmarks as? Set<Bookmark> {
            bookmarks = Array(set)
        } else if let ep = parent as? Episode, let set = ep.bookmarks as? Set<Bookmark> {
            bookmarks = Array(set)
        }
        return bookmarks.compactMap { bm -> ExportedBookmark? in
            guard let id = bm.id, let title = bm.title else { return nil }
            return ExportedBookmark(
                id: id,
                title: title,
                position: bm.position,
                note: bm.note,
                createdDate: bm.createdDate ?? Date()
            )
        }.sorted { $0.createdDate < $1.createdDate }
    }

    private static func readSourceParts(from audiobook: Audiobook) -> [ExportedSourcePart] {
        guard let parts = audiobook.sourceParts as? Set<AudiobookSourcePart> else { return [] }
        return parts.compactMap { part -> ExportedSourcePart? in
            guard let id = part.id else { return nil }

            let filename: String
            if let fileURL = part.fileURL {
                filename = fileURL.lastPathComponent
            } else if let relative = part.fileRelativePath {
                filename = relative
            } else {
                filename = "part_\(part.partIndex).mp3"
            }

            return ExportedSourcePart(
                id: id,
                partIndex: part.partIndex,
                title: part.title,
                filename: filename,
                startTime: part.startTime,
                duration: part.duration,
                fileSize: part.fileSize
            )
        }.sorted { $0.partIndex < $1.partIndex }
    }

    // MARK: Podcasts

    private static func readPodcasts(from context: NSManagedObjectContext) throws -> [ExportedPodcast] {
        let request: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(keyPath: \Podcast.title, ascending: true)]
        let podcasts = try context.fetch(request)

        return podcasts.compactMap { pod -> ExportedPodcast? in
            guard let id = pod.id,
                  let feedURL = pod.feedURL,
                  let title = pod.title else { return nil }

            return ExportedPodcast(
                id: id,
                feedURL: feedURL,
                title: title,
                author: pod.author,
                description: pod.value(forKey: "desc") as? String,
                language: pod.language,
                category: pod.category,
                showType: pod.showType,
                refreshInterval: pod.refreshInterval,
                autoDownload: pod.autoDownload,
                syncToWatch: pod.syncToWatch,
                customSpeed: pod.customSpeed,
                retentionPolicy: pod.retentionPolicy ?? "all",
                notificationsEnabled: pod.notificationsEnabled,
                episodes: readEpisodes(from: pod)
            )
        }
    }

    private static func readEpisodes(from podcast: Podcast) -> [ExportedEpisode] {
        guard let episodes = podcast.episodes as? Set<Episode> else { return [] }
        return episodes.compactMap { ep -> ExportedEpisode? in
            guard let id = ep.id,
                  let guid = ep.guid,
                  let title = ep.title else { return nil }

            let shouldSync = ep.watchSyncState?.shouldSync ?? false

            return ExportedEpisode(
                id: id,
                guid: guid,
                title: title,
                description: ep.value(forKey: "desc") as? String,
                pubDate: ep.pubDate ?? Date(),
                duration: ep.duration,
                enclosureURL: ep.enclosureURL ?? "",
                enclosureType: ep.enclosureType,
                enclosureLength: ep.enclosureLength,
                seasonNumber: ep.seasonNumber as? Int16,
                episodeNumber: ep.episodeNumber as? Int16,
                currentTime: ep.currentTime,
                isPlayed: ep.isPlayed,
                isNew: ep.isNew,
                isFavorite: ep.isFavorite,
                playedDate: ep.playedDate,
                dateAdded: ep.dateAdded ?? Date(),
                chapterMarkers: ep.chapterMarkers,
                shouldSyncToWatch: shouldSync,
                bookmarks: readBookmarks(parent: ep)
            )
        }.sorted { $0.pubDate > $1.pubDate }
    }

    // MARK: Playlists

    private static func readPlaylists(from context: NSManagedObjectContext) throws -> [ExportedPlaylist] {
        let request: NSFetchRequest<Playlist> = Playlist.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        return try context.fetch(request).compactMap { playlist in
            guard let id = playlist.id,
                  let title = playlist.title,
                  let createdAt = playlist.createdAt,
                  let updatedAt = playlist.updatedAt else { return nil }
            return ExportedPlaylist(
                id: id,
                title: title,
                createdAt: createdAt,
                updatedAt: updatedAt,
                syncToWatch: playlist.syncToWatch,
                items: playlist.orderedItems.compactMap(exportedPlaylistItem)
            )
        }
    }

    private static func exportedPlaylistItem(_ item: PlaylistItem) -> ExportedPlaylistItem? {
        guard let id = item.id,
              let addedAt = item.addedAt else { return nil }

        switch item.resolvedKind {
        case .episode:
            guard let episode = item.episode else { return nil }
            return ExportedPlaylistItem(
                id: id,
                sortOrder: item.sortOrder,
                addedAt: addedAt,
                kind: .episode,
                episodeId: episode.id,
                podcastId: episode.podcast?.id,
                episodeGuid: episode.guid,
                feedURL: episode.podcast?.feedURL
            )
        case .podcast:
            guard let podcast = item.podcast else { return nil }
            return ExportedPlaylistItem(
                id: id,
                sortOrder: item.sortOrder,
                addedAt: addedAt,
                kind: .show,
                episodeId: nil,
                podcastId: podcast.id,
                episodeGuid: nil,
                feedURL: podcast.feedURL
            )
        case .invalid:
            return nil
        }
    }
}

// MARK: - Errors

enum ExportError: LocalizedError {
    case emptyLibrary
    case noSubscriptions
    case encodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyLibrary:
            return "Nothing to export — your library is empty."
        case .noSubscriptions:
            return "Nothing to export — you aren’t subscribed to any podcasts."
        case .encodingFailed(let detail):
            return "Export failed: \(detail)"
        }
    }
}
