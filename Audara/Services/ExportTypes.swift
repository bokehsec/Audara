//
//  ExportTypes.swift
//  Audara
//
//  Codable value types for the export/import schema.
//

import Foundation

// MARK: - Schema Constants

enum ExportSchema {
    static let currentVersion = 3
    static let pendingURIScheme = "audara-pending"

    /// JSON output formatting used for both export encoding and checksum validation.
    /// Must be identical in both places to ensure checksum round-trip correctness.
    static let jsonEncodingFormatting: JSONEncoder.OutputFormatting = [.prettyPrinted, .sortedKeys]
}

// MARK: - Root Export Structure

struct AudaraExport: Codable, Equatable {
    let schemaVersion: Int
    let exportDate: Date
    let appVersion: String
    var checksum: String? // nil during encoding; computed afterwards
    var preferences: [String: ExportPreferenceValue]?
    var audiobooks: [ExportedAudiobook]?
    var podcasts: [ExportedPodcast]?
    var playlists: [ExportedPlaylist]?

    enum CodingKeys: String, CodingKey {
        case schemaVersion, exportDate, appVersion, checksum,
             preferences, audiobooks, podcasts, playlists
    }
}

// MARK: - Preference Value (wraps polymorphic UserDefaults)

enum ExportPreferenceValue: Codable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)

    var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let v = try? container.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? container.decode(Int.self) {
            self = .int(v)
        } else if let v = try? container.decode(Double.self) {
            self = .double(v)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .int(let v):    try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v):   try container.encode(v)
        }
    }

    /// Apply this value to UserDefaults for the given key.
    func apply(to defaults: UserDefaults, forKey key: String) {
        switch self {
        case .string(let v): defaults.set(v, forKey: key)
        case .int(let v):    defaults.set(v, forKey: key)
        case .double(let v): defaults.set(v, forKey: key)
        case .bool(let v):   defaults.set(v, forKey: key)
        }
    }
}

// MARK: - Audiobook Types

struct ExportedAudiobook: Codable, Equatable {
    let id: UUID
    let title: String
    let author: String?
    let description: String?
    let filename: String
    let duration: Double
    let currentTime: Double
    let isCompleted: Bool
    let lastPlayedDate: Date?
    let dateAdded: Date
    let localMirrorRelativePath: String?
    let shouldSyncToWatch: Bool
    /// Optional so backups written before per-book speed still decode.
    var customSpeed: Double? = nil
    var chapters: [ExportedChapter]
    var bookmarks: [ExportedBookmark]
    var sourceParts: [ExportedSourcePart]

    enum CodingKeys: String, CodingKey {
        case id, title, author, description, filename, duration,
             currentTime, isCompleted, lastPlayedDate, dateAdded,
             localMirrorRelativePath, shouldSyncToWatch, customSpeed,
             chapters, bookmarks, sourceParts
    }
}

struct ExportedChapter: Codable, Equatable {
    let id: UUID
    let title: String
    let startTime: Double
    let duration: Double
}

struct ExportedBookmark: Codable, Equatable {
    let id: UUID
    let title: String
    let position: Double
    let note: String?
    let createdDate: Date
}

struct ExportedSourcePart: Codable, Equatable {
    let id: UUID
    let partIndex: Int32
    let title: String?
    let filename: String
    let startTime: Double
    let duration: Double
    let fileSize: Int64
}

// MARK: - Podcast Types

struct ExportedPodcast: Codable, Equatable {
    let id: UUID
    let feedURL: String
    let title: String
    let author: String?
    let description: String?
    let language: String?
    let category: String?
    let showType: String?
    let refreshInterval: Int32
    let autoDownload: Bool
    let syncToWatch: Bool
    let customSpeed: Double
    let retentionPolicy: String
    let notificationsEnabled: Bool
    var episodes: [ExportedEpisode]

    enum CodingKeys: String, CodingKey {
        case id, feedURL, title, author, description, language,
             category, showType, refreshInterval, autoDownload,
             syncToWatch, customSpeed, retentionPolicy, notificationsEnabled,
             episodes
    }
}

struct ExportedEpisode: Codable, Equatable {
    let id: UUID
    let guid: String
    let title: String
    let description: String?
    let pubDate: Date
    let duration: Double
    let enclosureURL: String
    let enclosureType: String?
    let enclosureLength: Int64
    let seasonNumber: Int16?
    let episodeNumber: Int16?
    let currentTime: Double
    let isPlayed: Bool
    let isNew: Bool
    let isFavorite: Bool
    let playedDate: Date?
    let dateAdded: Date
    let chapterMarkers: String?
    let shouldSyncToWatch: Bool
    var bookmarks: [ExportedBookmark]

    enum CodingKeys: String, CodingKey {
        case id, guid, title, description, pubDate, duration,
             enclosureURL, enclosureType, enclosureLength,
             seasonNumber, episodeNumber, currentTime,
             isPlayed, isNew, isFavorite,
             playedDate, dateAdded, chapterMarkers,
             shouldSyncToWatch, bookmarks
    }
}

// MARK: - Pre-retirement compat

/// Pre-retirement opt-in signals read from backups authored before the
/// On Deck retirement change (schemaVersion ≤ 2). Used solely by the
/// import path to fold legacy `includeInOnDeck == YES` shows into the
/// seeded `onDeck` smart playlist's `selectedPodcastIDs` rule at the
/// next latch-bumped seed (via `PodcastService.harvestOnDeckPodcastIDs`).
/// The Core Data attributes (`Podcast.includeInOnDeck`,
/// `Podcast.isOnDeckSuppressed`, `Episode.isArchivedFromOnDeck`) survive
/// Phase 9 — only the export/import shape is stripped here. The schema
/// attributes are removed in the final schema-drop phase once every
/// consumer has been repointed.
struct LegacyOnDeckSignals: Equatable {
    var podcastFeedURLsOptedIn: Set<String> = []
    var podcastFeedURLsSuppressed: Set<String> = []

    static let empty = LegacyOnDeckSignals()
}

/// Decodes ONLY the pre-retirement On Deck opt-in fields from a backup's
/// raw JSON. `Codable` silently ignores unknown keys, so the main
/// `AudaraExport` decoder won't surface these fields once they're
/// stripped from the export shape. This envelope provides a side
/// channel for back-compat extraction during `parseData`.
struct LegacyOnDeckSignalsEnvelope: Decodable {
    struct Podcast: Decodable {
        let feedURL: String
        let includeInOnDeck: Bool?
        let isOnDeckSuppressed: Bool?
    }
    let podcasts: [Podcast]?

    func toSignals() -> LegacyOnDeckSignals {
        var signals = LegacyOnDeckSignals()
        for podcast in podcasts ?? [] {
            if podcast.includeInOnDeck == true {
                signals.podcastFeedURLsOptedIn.insert(podcast.feedURL)
            }
            if podcast.isOnDeckSuppressed == true {
                signals.podcastFeedURLsSuppressed.insert(podcast.feedURL)
            }
        }
        return signals
    }

    /// Best-effort extraction: returns `.empty` on any decode failure since
    /// old backups without these fields shouldn't block import.
    static func decode(from data: Data) -> LegacyOnDeckSignals {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Self.self, from: data))?.toSignals() ?? .empty
    }
}

// MARK: - Playlist Types

struct ExportedPlaylist: Codable, Equatable {
    let id: UUID
    let title: String
    let createdAt: Date
    let updatedAt: Date
    let syncToWatch: Bool
    var items: [ExportedPlaylistItem]

    init(id: UUID, title: String, createdAt: Date, updatedAt: Date, syncToWatch: Bool = false, items: [ExportedPlaylistItem]) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.syncToWatch = syncToWatch
        self.items = items
    }
}

struct ExportedPlaylistItem: Codable, Equatable {
    enum Kind: String, Codable {
        case episode
        case show
    }

    let id: UUID
    let sortOrder: Int32
    let addedAt: Date
    let kind: Kind
    let episodeId: UUID?
    let podcastId: UUID?
    let episodeGuid: String?
    let feedURL: String?
}

// MARK: - Import Preview (dry-run result)

struct ImportPreview {
    let newPodcastCount: Int
    let mergedPodcastCount: Int
    let newEpisodeCount: Int
    let mergedEpisodeCount: Int
    let newAudiobookCount: Int
    let matchedAudiobookCount: Int
    let preferenceCount: Int
    let playlistCount: Int
    let audiobookPreviews: [AudiobookMatchPreview]
}

struct AudiobookMatchPreview: Identifiable {
    let id = UUID()
    let title: String
    let author: String?
    let matched: Bool
    let matchMethod: String? // "id", "filename", "title", nil (unmatched)
}

// MARK: - Import Result

struct ImportResult {
    let podcastsImported: Int
    let podcastsMerged: Int
    let episodesImported: Int
    let episodesMerged: Int
    let audiobooksImported: Int
    let audiobooksMatched: Int
    let preferencesApplied: Int
    let pendingAudiobooks: Int
    let playlistsImported: Int
    let playlistItemsSkipped: Int
}

// MARK: - UserDefaults Denylist

enum ExportDenylist {
    static let userDefaultsKeys: Set<String> = [
        "phone_player_relative_volume",
        "phone_player_volume",
        "phone_playback_restore_context_v1",
        "com.audara.icloudMigrationCompleted_v1",
        "com.audara.lastSuccessfulPodcastRefreshAt",
        "diagnostic_log_capture_enabled",
        "fullScreenDetailsHintSeen",
        "VerboseNSLog",
        "audara.hasLaunchedBefore",
        "autoDownloadNewEpisodesSeeded",
        "MetadataLookupRetryNormalizedTitleV1"
    ]

    /// Keys whose prefix matches should be excluded (transient operational state).
    static let userDefaultsPrefixes: [String] = [
        "phone_position_updated_",
        "phone_episode_position_updated_",
        "watchSegmentationRepairInProgress_",
        "podcastStorageMaintenance."
    ]

    static func isExcluded(key: String) -> Bool {
        if userDefaultsKeys.contains(key) { return true }
        for prefix in userDefaultsPrefixes {
            if key.hasPrefix(prefix) { return true }
        }
        return false
    }
}
