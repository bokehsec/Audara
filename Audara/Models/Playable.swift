//
//  Playable.swift
//  Audara
//
//  Created on 2025-12-29.
//  TASK-103: Playable Protocol (Pre-implementation)
//
//  Shared protocol for AudioManager to support both Audiobooks and Podcast Episodes
//  This enables the existing playback infrastructure to handle both content types
//

import Foundation
import CoreData
import MediaPlayer
import CryptoKit

private enum PlayableIdentityFallback {
    private static let lock = NSLock()
    private static var loggedKeys = Set<String>()

    static func fallbackID(for managedObject: NSManagedObject, entityName: String) -> UUID {
        let uri = managedObject.objectID.uriRepresentation().absoluteString
        logOnceIfNeeded(key: uri, entityName: entityName)

        let digest = SHA256.hash(data: Data(uri.utf8))
        let bytes = Array(digest.prefix(16))

        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func logOnceIfNeeded(key: String, entityName: String) {
        lock.lock()
        let inserted = loggedKeys.insert(key).inserted
        lock.unlock()

        guard inserted else { return }
        #if DEBUG
        print("⚠️ \(entityName) missing persisted UUID; using deterministic fallback derived from objectID")
        #endif
    }
}

/// Protocol defining playable content (audiobooks and podcast episodes)
/// Allows AudioManager to work with both types without modification
protocol Playable {

    // MARK: - Identity

    /// Unique identifier for the playable item
    var playableId: UUID { get }

    /// Type of playable content
    var playableType: PlayableType { get }

    // MARK: - Metadata

    /// Display title of the content
    var playableTitle: String { get }

    /// Author/creator of the content
    /// For audiobooks: book author
    /// For episodes: podcast name
    var playableAuthor: String? { get }

    /// Subtitle or additional context
    /// For audiobooks: nil or book subtitle
    /// For episodes: episode description or podcast subtitle
    var playableSubtitle: String? { get }

    /// Artwork image data (PNG or JPEG)
    var playableArtwork: Data? { get }

    // MARK: - Playback

    /// Total duration in seconds
    var playableDuration: TimeInterval { get }

    /// Current playback position in seconds
    var playableCurrentTime: TimeInterval { get set }

    /// Local file URL (for downloaded content)
    /// Returns nil if content is not available locally
    var playableFileURL: URL? { get }

    /// Remote stream URL (for streaming content)
    /// Returns nil if content must be played from local file
    var playableStreamURL: URL? { get }

    /// Whether content is available for playback
    /// Returns true if either local file exists or stream URL is available
    var isPlayable: Bool { get }

    // MARK: - Chapters

    /// Whether the content has chapter markers
    var hasChapters: Bool { get }

    /// Chapter data (if available)
    /// For audiobooks: embedded chapter markers
    /// For podcasts: chapter markers from feed (if present)
    var playableChapters: [PlayableChapter]? { get }

    // MARK: - State

    /// Whether the content has been fully played
    var isCompleted: Bool { get set }

    /// Last played date (for sorting and filtering)
    var lastPlayedDate: Date? { get set }

    // MARK: - Persistence

    /// Save current playback state to Core Data
    func savePlaybackState() throws
}

// MARK: - Supporting Types

/// Type of playable content
enum PlayableType: String {
    case audiobook = "Audiobook"
    case podcastEpisode = "Podcast Episode"

    /// Skip forward interval for this content type
    var skipForwardInterval: TimeInterval {
        return AppPreferences.skipForwardInterval()
    }

    /// Skip backward interval for this content type
    var skipBackwardInterval: TimeInterval {
        return AppPreferences.skipBackwardInterval()
    }

    /// Media type for Now Playing info
    var mediaType: UInt {
        switch self {
        case .audiobook:
            return MPMediaType.audioBook.rawValue
        case .podcastEpisode:
            return MPMediaType.podcast.rawValue
        }
    }
}

/// Chapter information for playable content
struct PlayableChapter {
    let title: String
    let startTime: TimeInterval
    let duration: TimeInterval

    var endTime: TimeInterval {
        startTime + duration
    }
}

// MARK: - Default Implementations

extension Playable {

    /// Default implementation: no subtitle
    var playableSubtitle: String? { nil }

    /// Default implementation: check for local file or stream URL
    var isPlayable: Bool {
        playableFileURL != nil || playableStreamURL != nil
    }

    /// Default implementation: no chapters
    var hasChapters: Bool {
        playableChapters?.isEmpty == false
    }

    /// Default implementation: no chapters
    var playableChapters: [PlayableChapter]? { nil }
}

// MARK: - Audiobook Conformance

extension Audiobook: Playable {

    var playableId: UUID {
        id ?? PlayableIdentityFallback.fallbackID(for: self, entityName: "Audiobook")
    }

    var playableType: PlayableType {
        .audiobook
    }

    var playableTitle: String {
        title ?? "Unknown Audiobook"
    }

    var playableAuthor: String? {
        author
    }

    var playableSubtitle: String? {
        desc
    }

    var playableArtwork: Data? {
        artwork
    }

    var playableDuration: TimeInterval {
        duration
    }

    var playableCurrentTime: TimeInterval {
        get { currentTime }
        set { currentTime = newValue }
    }

    var playableFileURL: URL? {
        // For multi-segment audiobooks, AudioManager handles segment switching
        // Return the first segment's URL or the single file URL
        if let segments = segments?.allObjects as? [AudiobookSegment],
           let firstSegment = segments.sorted(by: { $0.segmentIndex < $1.segmentIndex }).first {
            return firstSegment.fileURL
        }
        return fileURL
    }

    var playableStreamURL: URL? {
        // Audiobooks are always local files, never streamed
        nil
    }

    var playableChapters: [PlayableChapter]? {
        guard let chapters = chapters?.allObjects as? [Chapter] else {
            return nil
        }

        return chapters
            .sorted { $0.startTime < $1.startTime }
            .map { chapter in
                PlayableChapter(
                    title: chapter.title ?? "Chapter",
                    startTime: chapter.startTime,
                    duration: chapter.duration
                )
            }
    }

    func savePlaybackState() throws {
        guard let context = managedObjectContext else {
            throw PlayableError.noContext
        }

        try context.save()
    }
}

// MARK: - Episode Conformance

extension Episode: Playable {

    var playableId: UUID {
        id ?? PlayableIdentityFallback.fallbackID(for: self, entityName: "Episode")
    }

    var playableType: PlayableType {
        .podcastEpisode
    }

    var playableTitle: String {
        title ?? "Unknown Episode"
    }

    var playableAuthor: String? {
        // Use podcast name as author
        podcast?.title
    }

    var playableSubtitle: String? {
        // Use episode description as subtitle
        desc
    }

    var playableArtwork: Data? {
        // Use episode-specific artwork if available, otherwise podcast artwork
        podcast?.artworkData
    }

    var playableDuration: TimeInterval {
        duration
    }

    var playableCurrentTime: TimeInterval {
        get { currentTime }
        set { currentTime = newValue }
    }

    var playableFileURL: URL? {
        guard let localPath = localFileURL else {
            return nil
        }
        let storage = StorageService.shared
        let fm = FileManager.default
        if localPath.hasPrefix("/") {
            let absoluteURL = URL(fileURLWithPath: localPath)
            if fm.fileExists(atPath: absoluteURL.path) {
                return validatedLocalEpisodeURL(absoluteURL, storedPath: localPath, storage: storage)
            }
            if let rebasedURL = storage.rebaseToCurrentDocumentsIfPossible(absoluteURL) {
                return validatedLocalEpisodeURL(rebasedURL, storedPath: localPath, storage: storage)
            }
            return nil
        }
        if let existing = storage.existingPodcastFileURL(for: localPath) {
            return validatedLocalEpisodeURL(existing, storedPath: localPath, storage: storage)
        }
        return nil
    }

    private func validatedLocalEpisodeURL(_ url: URL, storedPath: String, storage: StorageService) -> URL? {
        guard let episodeId = id else { return url }
        guard let fileEpisodeId = storage.episodeUUIDFromStoredPodcastPath(storedPath) else {
            return url
        }

        guard fileEpisodeId == episodeId else {
            #if DEBUG
            print("⚠️ Episode/file mismatch repaired for \(title ?? "Unknown"): episodeId=\(episodeId), fileEpisodeId=\(fileEpisodeId)")
            #endif
            // Delete the physical file to prevent orphans on disk
            try? FileManager.default.removeItem(at: url)
            localFileURL = nil
            return nil
        }

        return url
    }

    var playableStreamURL: URL? {
        guard playableFileURL == nil else {
            // If we have a local file, don't stream
            return nil
        }
        guard let urlString = enclosureURL else { return nil }
        return URL(string: urlString)
    }

    var playableChapters: [PlayableChapter]? {
        // Podcast episode chapters are intentionally not supported.
        //
        // This is a deliberate scope boundary, not a stub: the feature has no
        // data source today. `PodcastFeedFetcher` does not parse any chapter
        // namespace (e.g. Podlove Simple Chapters `<psc:chapters>` or the
        // Podcasting 2.0 `<podcast:chapters>` JSON URL), so `chapterMarkers` is
        // never populated from feeds — it only round-trips through data
        // export/import. The player's chapter UI is also audiobook-only:
        // `AudioManager.preparePlaybackSections(for:)` reads chapters from embedded
        // audio-file metadata via `currentAudiobook`, never from this property.
        //
        // Enabling podcast chapters is a multi-layer feature (feed parsing +
        // `chapterMarkers` population + routing the player's chapter loader
        // through `playableChapters` for episodes), not a one-line decode here.
        nil
    }

    var isPlayable: Bool {
        playableFileURL != nil || playableStreamURL != nil
    }

    var hasChapters: Bool {
        playableChapters != nil
    }

    var isCompleted: Bool {
        get { isPlayed }
        set { isPlayed = newValue }
    }

    var lastPlayedDate: Date? {
        get { playedDate }
        set { playedDate = newValue }
    }

    func savePlaybackState() throws {
        guard let context = managedObjectContext else {
            throw PlayableError.noContext
        }

        if PlaybackCompletionPolicy.isComplete(currentTime: currentTime, duration: duration) {
            isPlayed = true
            isNew = false
            playedDate = Date()
            currentTime = 0
        }

        try context.save()
    }
}

// MARK: - Errors

enum PlayableError: LocalizedError {
    case noContext
    case invalidURL
    case fileNotFound

    var errorDescription: String? {
        switch self {
        case .noContext:
            return "No managed object context available"
        case .invalidURL:
            return "Invalid URL for playable content"
        case .fileNotFound:
            return "Playable file not found at expected location"
        }
    }
}

// MARK: - Convenience Extensions

extension Playable {

    /// Progress percentage (0.0 to 1.0)
    var playbackProgress: Double {
        guard playableDuration > 0 else { return 0 }
        return min(1.0, playableCurrentTime / playableDuration)
    }

    /// Time remaining in seconds
    var timeRemaining: TimeInterval {
        max(0, playableDuration - playableCurrentTime)
    }

    /// Formatted current time (e.g., "1:23:45")
    var formattedCurrentTime: String {
        formatTimeInterval(playableCurrentTime)
    }

    /// Formatted duration (e.g., "2:30:00")
    var formattedDuration: String {
        formatTimeInterval(playableDuration)
    }

    /// Formatted time remaining (e.g., "1:06:15 left")
    var formattedTimeRemaining: String {
        formatTimeInterval(timeRemaining) + " left"
    }

    private func formatTimeInterval(_ interval: TimeInterval) -> String {
        let hours = Int(interval) / 3600
        let minutes = Int(interval) / 60 % 60
        let seconds = Int(interval) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }
}

// MARK: - Usage Examples

/*
 How AudioManager will use Playable:

 class AudioManager {
     private var currentPlayable: Playable?

     func loadPlayable(_ playable: Playable) {
         currentPlayable = playable

         // Determine source URL
         let url: URL
         if let localURL = playable.playableFileURL {
             // Play from local file
             url = localURL
         } else if let streamURL = playable.playableStreamURL {
             // Stream from remote URL
             url = streamURL
         } else {
             // Not playable
             return
         }

         // Load into AVPlayer
         player = AVPlayer(url: url)

         // Restore playback position
         let startTime = CMTime(seconds: playable.playableCurrentTime, preferredTimescale: 1)
         player.seek(to: startTime)

         // Update Now Playing info
         updateNowPlayingInfo(for: playable)
     }

     func skipForward() {
         guard let playable = currentPlayable else { return }
         let interval = playable.playableType.skipForwardInterval
         seek(to: playable.playableCurrentTime + interval)
     }

     func skipBackward() {
         guard let playable = currentPlayable else { return }
         let interval = playable.playableType.skipBackwardInterval
         seek(to: max(0, playable.playableCurrentTime - interval))
     }

     func saveProgress() {
         guard var playable = currentPlayable else { return }
         playable.playableCurrentTime = currentTime
         try? playable.savePlaybackState()
     }
 }

 Usage in UI:

 struct PlayerView: View {
     let playable: Playable

     var body: some View {
         VStack {
             Text(playable.playableTitle)
             Text(playable.playableAuthor ?? "Unknown")
             Text(playable.formattedTimeRemaining)

             ProgressView(value: playable.playbackProgress)
         }
     }
 }

 // Works with both audiobooks and episodes:
 PlayerView(playable: audiobook)  // Audiobook conformance
 PlayerView(playable: episode)    // Episode conformance (Phase 1)
 */
