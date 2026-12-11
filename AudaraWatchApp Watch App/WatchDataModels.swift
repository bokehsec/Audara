import Foundation

struct WatchChapter: Identifiable, Equatable {
    let id: UUID
    let title: String
    let startTime: Double
    let duration: Double
    
    init(from dictionary: [String: Any]) {
        id = UUID(uuidString: dictionary["id"] as? String ?? "") ?? UUID()
        title = dictionary["title"] as? String ?? ""
        startTime = dictionary["startTime"] as? Double ?? 0
        duration = dictionary["duration"] as? Double ?? 0
    }

    // Convenience initializer for previews and local construction
    init(id: UUID = UUID(), title: String, startTime: Double, duration: Double = 0) {
        self.id = id
        self.title = title
        self.startTime = startTime
        self.duration = duration
    }
}

struct WatchBookmark: Identifiable, Equatable {
    let id: UUID
    let title: String
    let position: Double
    let note: String
    let createdDate: Date
    
    init(from dictionary: [String: Any]) {
        id = UUID(uuidString: dictionary["id"] as? String ?? "") ?? UUID()
        title = dictionary["title"] as? String ?? ""
        position = dictionary["position"] as? Double ?? 0
        note = dictionary["note"] as? String ?? ""
        let timestamp = dictionary["createdDate"] as? Double ?? 0
        createdDate = Date(timeIntervalSince1970: timestamp)
    }

    // Convenience initializer for previews and local construction
    init(id: UUID = UUID(), title: String, note: String = "", position: Double, createdDate: Date = Date()) {
        self.id = id
        self.title = title
        self.position = position
        self.note = note
        self.createdDate = createdDate
    }
}

struct WatchAudioSegment: Identifiable, Equatable {
    let id: UUID
    let segmentIndex: Int
    let title: String?
    let startTime: Double
    let duration: Double
    let fileSize: Int64
    let isChapterBased: Bool
    let chapterTitle: String?
    let checksum: String?

    /// Sentinel used when a payload carries no parseable segment id.
    ///
    /// Minting a fresh `UUID()` here would be actively harmful: this id is what playback
    /// validates on-disk files against, so a random value is not "unknown" but "guaranteed
    /// mismatch" — it makes every correct file unplayable. The sentinel lets consumers
    /// recognise the absence and fall back to size-only validation instead.
    static let unknownID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    /// True when this segment carries a real identity from a manifest or file record.
    var hasKnownID: Bool { id != Self.unknownID }

    init(from dictionary: [String: Any]) {
        id = UUID(uuidString: dictionary["id"] as? String ?? "") ?? Self.unknownID
        if let intValue = dictionary["segmentIndex"] as? Int {
            segmentIndex = intValue
        } else if let number = dictionary["segmentIndex"] as? NSNumber {
            segmentIndex = number.intValue
        } else {
            segmentIndex = 0
        }
        title = dictionary["title"] as? String
        startTime = dictionary["startTime"] as? Double ?? 0
        duration = dictionary["duration"] as? Double ?? 0
        if let int64Value = dictionary["fileSize"] as? Int64 {
            fileSize = int64Value
        } else if let intValue = dictionary["fileSize"] as? Int {
            fileSize = Int64(intValue)
        } else if let number = dictionary["fileSize"] as? NSNumber {
            fileSize = number.int64Value
        } else {
            fileSize = 0
        }
        isChapterBased = dictionary["isChapterBased"] as? Bool ?? false
        chapterTitle = dictionary["chapterTitle"] as? String
        checksum = dictionary["checksum"] as? String
    }
}

struct WatchAudiobook: Identifiable, Equatable {
    let id: UUID
    let title: String?
    let author: String?
    let duration: Double
    let isCompleted: Bool
    let lastPlayedDate: Date?
    let dateAdded: Date?
    let chapters: [WatchChapter]
    let bookmarks: [WatchBookmark]
    let segments: [WatchAudioSegment]
    let artwork: Data?
    let hasBookmarkPayload: Bool
    
    var hasSegments: Bool {
        return !segments.isEmpty
    }

    init(from dictionary: [String: Any]) {
        #if DEBUG
        print("⌚ WatchAudiobook init with dictionary keys: \(Array(dictionary.keys))")
        #endif

        // Debug logging for chapter/segment data presence.
        let chaptersArray = dictionary["chapters"] as? [[String: Any]]
        let segmentsArray = dictionary["segments"] as? [[String: Any]]
        let chapterCount = chaptersArray?.count ?? 0
        let segmentCount = segmentsArray?.count ?? 0

        if chapterCount > 0 {
            #if DEBUG
            print("⌚ Received \(chapterCount) chapters from iPhone")
            #endif
        } else if segmentCount > 0 {
            #if DEBUG
            print("⌚ Chapters omitted (segments-only payload) from iPhone")
            #endif
        } else {
            #if DEBUG
            print("⌚ No chapter metadata in payload")
            #endif
        }

        if segmentCount > 0 {
            #if DEBUG
            print("⌚ Received \(segmentCount) segments from iPhone")
            #endif
        } else {
            #if DEBUG
            print("⌚ No segment metadata in payload")
            #endif
        }
        
        // Handle UUID from string if needed
        if let idString = dictionary["id"] as? String {
            id = UUID(uuidString: idString) ?? UUID()
        } else {
            id = dictionary["id"] as? UUID ?? UUID()
        }
        
        title = dictionary["title"] as? String
        author = dictionary["author"] as? String
        duration = dictionary["duration"] as? Double ?? 0
        isCompleted = dictionary["isCompleted"] as? Bool ?? false
        
        // Handle dates
        if let lastPlayedTimestamp = dictionary["lastPlayedDate"] as? Double, lastPlayedTimestamp > 0 {
            lastPlayedDate = Date(timeIntervalSince1970: lastPlayedTimestamp)
        } else {
            lastPlayedDate = nil
        }
        
        if let dateAddedTimestamp = dictionary["dateAdded"] as? Double, dateAddedTimestamp > 0 {
            dateAdded = Date(timeIntervalSince1970: dateAddedTimestamp)
        } else {
            dateAdded = nil
        }
        
        // Parse chapters
        if let chaptersArray = dictionary["chapters"] as? [[String: Any]] {
            chapters = chaptersArray.map { WatchChapter(from: $0) }
        } else {
            chapters = []
        }
        
        // Parse bookmarks
        hasBookmarkPayload = dictionary.keys.contains("bookmarks")
        if let bookmarksArray = dictionary["bookmarks"] as? [[String: Any]] {
            bookmarks = bookmarksArray.map { WatchBookmark(from: $0) }
        } else {
            bookmarks = []
        }
        
        // Parse segments
        if let segmentsArray = dictionary["segments"] as? [[String: Any]] {
            segments = segmentsArray.map { WatchAudioSegment(from: $0) }
        } else {
            segments = []
        }
        
        // Parse artwork
        if let artworkString = dictionary["artwork"] as? String, !artworkString.isEmpty {
            artwork = Data(base64Encoded: artworkString)
        } else {
            artwork = nil
        }
        
        #if DEBUG
        print("⌚ Created WatchAudiobook - id: \(id), title: '\(title ?? "nil")', author: '\(author ?? "nil")', duration: \(duration), chapters: \(chapters.count), bookmarks: \(bookmarks.count), segments: \(segments.count), hasArtwork: \(artwork != nil)")
        #endif
    }

    // Convenience initializer to support previews and test data
    init(id: UUID = UUID(),
         title: String?,
         author: String?,
         coverImageData: Data? = nil,
         duration: Double,
         chapters: [WatchChapter] = [],
         bookmarks: [WatchBookmark] = [],
         segments: [WatchAudioSegment] = [],
         dateAdded: Date? = nil,
         lastPlayedDate: Date? = nil,
         hasSegments: Bool? = nil,
         hasBookmarkPayload: Bool = true,
         isCompleted: Bool = false) {
        self.id = id
        self.title = title
        self.author = author
        self.duration = duration
        self.isCompleted = isCompleted
        self.lastPlayedDate = lastPlayedDate
        self.dateAdded = dateAdded
        self.chapters = chapters
        self.bookmarks = bookmarks
        self.segments = segments
        self.artwork = coverImageData
        self.hasBookmarkPayload = hasBookmarkPayload
    }
}

// MARK: - Podcast Episode Models

struct WatchPodcast: Identifiable, Equatable {
    let id: UUID
    let title: String
    let author: String?
    let artworkData: Data?

    init(id: UUID, title: String, author: String? = nil, artworkData: Data? = nil) {
        self.id = id
        self.title = title
        self.author = author
        self.artworkData = artworkData
    }
}

struct WatchEpisode: Identifiable, Equatable {
    let id: UUID
    let podcastId: UUID
    let title: String
    let podcastTitle: String?
    let duration: Double
    let currentTime: Double
    let artworkData: Data?

    init(id: UUID, podcastId: UUID, title: String, podcastTitle: String? = nil, duration: Double = 0, currentTime: Double = 0, artworkData: Data? = nil) {
        self.id = id
        self.podcastId = podcastId
        self.title = title
        self.podcastTitle = podcastTitle
        self.duration = duration
        self.currentTime = currentTime
        self.artworkData = artworkData
    }

    init(from dictionary: [String: Any]) {
        self.id = (dictionary["id"] as? String).flatMap(UUID.init) ?? UUID()
        self.podcastId = (dictionary["podcastId"] as? String).flatMap(UUID.init) ?? UUID()
        self.title = dictionary["title"] as? String ?? "Episode"
        self.podcastTitle = dictionary["podcastTitle"] as? String
        self.duration = dictionary["duration"] as? Double ?? 0
        self.currentTime = dictionary["currentTime"] as? Double ?? 0
        self.artworkData = (dictionary["artworkData"] as? String).flatMap { Data(base64Encoded: $0) }
    }
}

enum WatchContinueListeningKind: String, Equatable {
    case audiobook
    case episode
}

struct WatchContinueListeningItem: Identifiable, Equatable {
    // id is kind-prefixed so audiobook and episode UUIDs cannot collide as SwiftUI keys.
    let id: String
    let contentID: UUID
    let kind: WatchContinueListeningKind
    let title: String
    let subtitle: String?
    let duration: Double
    let position: Double
    let activityDate: Date
    let artwork: Data?

    init(id: UUID, kind: WatchContinueListeningKind, title: String, subtitle: String?,
         duration: Double, position: Double, activityDate: Date, artwork: Data? = nil) {
        self.id = "\(kind.rawValue)_\(id.uuidString)"
        self.contentID = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.duration = duration
        self.position = position
        self.activityDate = activityDate
        self.artwork = artwork
    }

    init?(remoteDictionary: [String: Any]) {
        guard
            let idString = remoteDictionary["id"] as? String,
            let id = UUID(uuidString: idString),
            let contentType = remoteDictionary["contentType"] as? String
        else {
            return nil
        }

        let kind: WatchContinueListeningKind
        switch contentType {
        case "audiobook":
            kind = .audiobook
        case "podcastEpisode":
            kind = .episode
        default:
            return nil
        }

        let title = remoteDictionary["title"] as? String ?? "Untitled"
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let artworkData = (remoteDictionary["artworkData"] as? String).flatMap { Data(base64Encoded: $0) }
        Log.info("📡 CONTINUE LISTENING ITEM: id=\(idString) kind=\(contentType) title='\(title)' hasArtwork=\(artworkData != nil) artworkBytes=\(artworkData?.count ?? 0)")
        self.init(
            id: id,
            kind: kind,
            title: title,
            subtitle: remoteDictionary["subtitle"] as? String,
            duration: remoteDictionary["duration"] as? Double ?? 0,
            position: remoteDictionary["position"] as? Double ?? 0,
            activityDate: Date(timeIntervalSince1970: remoteDictionary["positionUpdatedAt"] as? Double ?? 0),
            artwork: artworkData
        )
    }

    var formattedProgress: String {
        let elapsed = max(0, position)
        if duration > 0 {
            return "\(formatTime(elapsed)) of \(formatTime(duration))"
        }
        return formatTime(elapsed)
    }

    private func formatTime(_ time: Double) -> String {
        let totalSeconds = Int(max(0, time))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

struct WatchOnDeckItem: Identifiable, Equatable {
    let id: UUID
    let title: String
    let podcastTitle: String?
    let duration: Double
    let currentTime: Double
    let pubDate: Date?
    let hasLocalFile: Bool
    let artworkData: Data?

    init(
        id: UUID,
        title: String,
        podcastTitle: String? = nil,
        duration: Double = 0,
        currentTime: Double = 0,
        pubDate: Date? = nil,
        hasLocalFile: Bool = false,
        artworkData: Data? = nil
    ) {
        self.id = id
        self.title = title
        self.podcastTitle = podcastTitle
        self.duration = duration
        self.currentTime = currentTime
        self.pubDate = pubDate
        self.hasLocalFile = hasLocalFile
        self.artworkData = artworkData
    }

    init(from dictionary: [String: Any]) {
        id = UUID(uuidString: dictionary["id"] as? String ?? "") ?? UUID()
        title = dictionary["title"] as? String ?? "Unknown Episode"
        podcastTitle = dictionary["podcastTitle"] as? String
        duration = dictionary["duration"] as? Double ?? 0
        currentTime = dictionary["currentTime"] as? Double ?? 0
        let pubDateTimestamp = dictionary["pubDate"] as? Double ?? 0
        pubDate = pubDateTimestamp > 0 ? Date(timeIntervalSince1970: pubDateTimestamp) : nil
        hasLocalFile = dictionary["hasLocalFile"] as? Bool ?? false
        artworkData = (dictionary["artworkData"] as? String).flatMap { Data(base64Encoded: $0) }
        Log.info("📡 ON DECK ITEM: id=\(dictionary["id"] as? String ?? "?") title='\(dictionary["title"] as? String ?? "?")' hasArtwork=\(artworkData != nil) artworkBytes=\(artworkData?.count ?? 0)")
    }

    var formattedDuration: String {
        let safeDuration = duration.isFinite ? duration : 0
        let totalSeconds = Int(max(0, safeDuration))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    var isInProgress: Bool { currentTime > 0 }

    var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(1, currentTime / duration)
    }
}

struct WatchPlaylistItem: Identifiable, Equatable {
    enum Kind: String, Equatable {
        case episode
        case show
    }

    let id: UUID
    let kind: Kind
    let sortOrder: Int32
    let episodeId: UUID?
    let podcastId: UUID?
    let title: String
    let podcastTitle: String
    let artworkData: Data?

    init(from dictionary: [String: Any]) {
        id = UUID(uuidString: dictionary["episodeId"] as? String ?? dictionary["podcastId"] as? String ?? "") ?? UUID()
        kind = (dictionary["kind"] as? String) == "show" ? .show : .episode
        sortOrder = Int32(dictionary["sortOrder"] as? Int ?? 0)
        episodeId = (dictionary["episodeId"] as? String).flatMap { UUID(uuidString: $0) }
        podcastId = (dictionary["podcastId"] as? String).flatMap { UUID(uuidString: $0) }
        title = dictionary["title"] as? String ?? "Unknown"
        podcastTitle = dictionary["podcastTitle"] as? String ?? ""
        artworkData = (dictionary["artworkData"] as? String).flatMap { Data(base64Encoded: $0) }
    }
}

struct WatchPlaylistSummary: Identifiable, Equatable {
    let id: UUID
    let title: String
    let syncToWatch: Bool
    let items: [WatchPlaylistItem]

    init(from dictionary: [String: Any]) {
        id = UUID(uuidString: dictionary["id"] as? String ?? "") ?? UUID()
        title = dictionary["title"] as? String ?? "Untitled Playlist"
        syncToWatch = dictionary["syncToWatch"] as? Bool ?? false
        let rawItems = dictionary["items"] as? [[String: Any]] ?? []
        items = rawItems
            .map { WatchPlaylistItem(from: $0) }
            .sorted { $0.sortOrder < $1.sortOrder }
    }
}
