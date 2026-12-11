import SwiftUI
import Combine
import CoreData
import Intents
import Observation
import os

enum PlayerArtworkIdentity {
    static func cacheKey(for playable: Playable?) -> String {
        guard let playable else { return "" }

        if let episode = playable as? Episode {
            if let podcastId = episode.podcast?.id?.uuidString, !podcastId.isEmpty {
                return podcastId
            }
            if let artworkURL = episode.podcast?.artworkURL, !artworkURL.isEmpty {
                return artworkURL
            }
        }

        return playable.playableId.uuidString
    }
}

private enum PlaylistPlaybackDisposition {
    case advanced
    case notHandled
}

private struct PlaylistPlaybackContext {
    let playlistID: NSManagedObjectID
    var currentItemID: NSManagedObjectID
    var expandedShowEpisodeIDs: [NSManagedObjectID] = []
    var currentShowEpisodeIndex: Int = 0
}

// MARK: - "Next in <playlist>" suggestion

extension Notification.Name {
    /// Posted (any thread) whenever the stored "Next in <playlist>" suggestion changes.
    static let nextInPlaylistSuggestionDidChange = Notification.Name("nextInPlaylistSuggestionDidChange")
}

/// The next entry of a playlist the listener was playing, offered as the first On Deck row.
/// Identifiers are the models' own stable `id` UUIDs, so the value survives relaunches
/// without any Core Data change.
struct NextInPlaylistSuggestion: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case episode, audiobook }

    var playlistID: UUID
    var itemID: UUID
    var kind: Kind
    var createdAt: Date
}

/// One suggestion at a time (newest wins), kept in UserDefaults.
struct NextInPlaylistSuggestionStore: @unchecked Sendable {
    static let defaultsKey = "com.audara.nextInPlaylistSuggestion"
    static let shared = NextInPlaylistSuggestionStore(defaults: .standard)

    let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load() -> NextInPlaylistSuggestion? {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return nil }
        return try? JSONDecoder().decode(NextInPlaylistSuggestion.self, from: data)
    }

    func save(_ suggestion: NextInPlaylistSuggestion) {
        guard load() != suggestion, let data = try? JSONEncoder().encode(suggestion) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
        NotificationCenter.default.post(name: .nextInPlaylistSuggestionDidChange, object: nil)
    }

    func clear() {
        guard defaults.object(forKey: Self.defaultsKey) != nil else { return }
        defaults.removeObject(forKey: Self.defaultsKey)
        NotificationCenter.default.post(name: .nextInPlaylistSuggestionDidChange, object: nil)
    }

    /// Clears only when the stored suggestion belongs to `playlistID`.
    func clear(ifPlaylistID playlistID: UUID) {
        if load()?.playlistID == playlistID { clear() }
    }
}

/// Finds the entry that follows a finished one, without loading it.
enum PlaylistNextEntryResolver {
    static func playableEpisodes(for item: PlaylistItem, includeCompleted: Bool) -> [Episode] {
        switch item.resolvedKind {
        case .episode:
            guard let episode = item.episode, episode.isPlayable else { return [] }
            if includeCompleted || !episode.isPlayed {
                return [episode]
            }
            return []
        case .podcast:
            guard let podcast = item.podcast else { return [] }
            let episodes = PodcastEpisodeOrdering.playbackOrderedEpisodes(for: podcast)
                .filter(\.isPlayable)
            return includeCompleted ? episodes : episodes.filter { !$0.isPlayed }
        case .invalid:
            return []
        }
    }

    /// The next playable, not-finished episode after the current one. `expandedEpisodeIDs` is the
    /// resolved episode list (smart playlists, or the episodes of a whole-show item) and
    /// `currentEpisodeIndex` the position in it; manual playlists continue with the following items.
    static func nextUnfinishedEpisode(
        in playlist: Playlist,
        currentItemID: NSManagedObjectID,
        expandedEpisodeIDs: [NSManagedObjectID],
        currentEpisodeIndex: Int
    ) -> Episode? {
        guard let context = playlist.managedObjectContext else { return nil }
        var index = currentEpisodeIndex + 1
        while index < expandedEpisodeIDs.count {
            defer { index += 1 }
            if let episode = try? context.existingObject(with: expandedEpisodeIDs[index]) as? Episode,
               episode.isPlayable, !episode.isPlayed {
                return episode
            }
        }
        if playlist.isSmartPlaylist { return nil }

        let items = playlist.orderedItems
        guard let currentIndex = items.firstIndex(where: { $0.objectID == currentItemID }) else { return nil }
        for item in items.dropFirst(currentIndex + 1) {
            if let episode = playableEpisodes(for: item, includeCompleted: false).first {
                return episode
            }
        }
        return nil
    }
}

// Bookmark record backed by Core Data
struct BookmarkRecord {
    let id: UUID
    let timestamp: TimeInterval
    let title: String?
    let createdAt: Date
    let isAutoBookmark: Bool

    init(id: UUID = UUID(), timestamp: TimeInterval, title: String? = nil, createdAt: Date = Date(), isAutoBookmark: Bool = false) {
        self.id = id
        self.timestamp = timestamp
        self.title = title
        self.createdAt = createdAt
        self.isAutoBookmark = isAutoBookmark
    }
}

// Chapter info for UI
struct ChapterInfo {
    let timestamp: TimeInterval
    let title: String?

    init(timestamp: TimeInterval, title: String? = nil) {
        self.timestamp = timestamp
        self.title = title
    }
}

@MainActor
@Observable
class PlayerViewModel {
    private let saveLogger = Logger(subsystem: "com.audara.app", category: "playback")

    /// A silent save failure here loses playback-position writes (F3) — always log.
    private func saveViewContext(reason: StaticString) {
        do {
            try viewContext.save()
        } catch {
            saveLogger.error("Core Data save failed (\(reason, privacy: .public)): \(error.localizedDescription)")
        }
    }

    /// Sentinel value stored in Bookmark.note to identify auto-bookmarks (position safety net).
    nonisolated static let autoBookmarkNoteSentinel = "__auto_bookmark__"

    /// Maximum number of auto-bookmarks kept per audiobook/episode. One is the "live" slot that
    /// tracks the current position; the rest are frozen "before you moved" recovery points.
    nonisolated static let autoBookmarkMaxCount = 3

    /// Minimum position change (seconds) before the live auto-bookmark is re-written. Prevents
    /// pointless Core Data writes every 5s tick when the position hasn't meaningfully advanced.
    private static let autoBookmarkMinDelta: TimeInterval = 1.0

    /// The id of the current "live" auto-bookmark being updated in place. When a manual scrub
    /// freezes the live slot, this is cleared so the next upsert starts a fresh slot.
    private var liveAutoBookmarkID: UUID?

    /// Position last written to the live auto-bookmark, used to skip no-op writes.
    private var lastAutoBookmarkPosition: TimeInterval = -1

    /// Serial private-queue context for auto-bookmark writes, so the 5 s upsert and prune
    /// never touch the main thread and are applied in order.
    private var autoBookmarkBackgroundContext: NSManagedObjectContext?

    private struct AutoBookmarkTarget: Sendable {
        let objectID: NSManagedObjectID
        let isAudiobook: Bool
    }

    var currentAudiobook: Audiobook?
    var currentPlayable: Playable?
    private(set) var miniPlayerTitle = "Unknown Title"
    private(set) var miniPlayerPublishedDate: Date?
    private(set) var miniPlayerSecondaryLabel = "Audio"
    private(set) var miniPlayerFavoritePodcast = false
    var isPlaying = false
    var isBuffering = false
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var error: AudioError?
    var isLoading = false
    var playbackRate: Float = 1.0
    var sleepTimerActive = false
    var sleepTimerRemaining: TimeInterval = 0
    var showBookmarks = false
    var bookmarks: [BookmarkRecord] = []
    var showChapterList = false
    var chapters: [ChapterInfo] = []
    var playbackSections: [PlaybackSection] = []
    var currentChapterIndex: Int = 0
    var volume: Double = 1.0
    /// PinePods ad skipping (PP-2): ranges drawn on the scrubber, and the last automatic skip.
    var adSkipRanges: [AdRange] = []
    var adSkipEvent: AdSkipEvent?
    var artworkImage: UIImage? = nil
    var accentColor: Color = Color(red: 1.0, green: 69 / 255, blue: 0)
    var baseAccent: Color = Color(red: 1.0, green: 69 / 255, blue: 0)

    // Computed property for progress (0-1 range) used by UI controls
    var progress: Double {
        guard duration.isFinite, duration > 0, currentTime.isFinite else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    private let audioManager = AudioManager.shared
    private let viewContext: NSManagedObjectContext
    private var cancellables = Set<AnyCancellable>()
    private var artworkTask: Task<Void, Never>?
    private var playlistPlaybackContext: PlaylistPlaybackContext?
    /// Where "Next in <playlist>" suggestions are kept; tests inject their own defaults.
    var suggestionStore: NextInPlaylistSuggestionStore = .shared
    private var isPlaylistManagedLoad = false

    init(viewContext: NSManagedObjectContext, baseAccent: Color = Color(red: 1.0, green: 69 / 255, blue: 0)) {
        self.viewContext = viewContext
        self.baseAccent = baseAccent
        self.accentColor = baseAccent
        setupBindings()
    }

    func updateBaseAccent(_ accent: Color) {
        baseAccent = accent
        updateArtwork()
    }

    private func setupBindings() {
        audioManager.$playbackSections
            .sink { [weak self] sections in
                guard let self else { return }
                self.playbackSections = sections
                self.chapters = sections.map { ChapterInfo(timestamp: $0.start, title: $0.title) }
                self.updateCurrentChapter()
            }
            .store(in: &cancellables)

        audioManager.$isPlaying
            .sink { [weak self] v in
                self?.isPlaying = v
                RemoteTelemetry.playbackChanged(v)
            }
            .store(in: &cancellables)

        audioManager.$isBuffering
            .sink { [weak self] v in self?.isBuffering = v }
            .store(in: &cancellables)

        audioManager.$currentPlayable
            .sink { [weak self] playable in
                guard let self else { return }
                // When the playable changes, forget the previous title's live auto-bookmark
                // so the next upsert starts a fresh slot instead of reusing the old id.
                if self.currentPlayable?.playableId != playable?.playableId {
                    self.liveAutoBookmarkID = nil
                    self.lastAutoBookmarkPosition = -1
                }
                self.syncTimeAndDuration()
                self.currentPlayable = playable
                self.updateMiniPlayerIdentity()
                self.updateCurrentChapter()
                self.updateArtwork()
            }
            .store(in: &cancellables)

        audioManager.$currentAudiobook
            .sink { [weak self] audiobook in
                self?.syncTimeAndDuration()
                self?.currentAudiobook = audiobook
            }
            .store(in: &cancellables)

        audioManager.$playbackRate
            .sink { [weak self] v in self?.playbackRate = v }
            .store(in: &cancellables)

        audioManager.$sleepTimerActive
            .sink { [weak self] v in self?.sleepTimerActive = v }
            .store(in: &cancellables)

        audioManager.$sleepTimerRemaining
            .sink { [weak self] v in self?.sleepTimerRemaining = v }
            .store(in: &cancellables)

        audioManager.$volume
            .sink { [weak self] v in self?.volume = v }
            .store(in: &cancellables)

        audioManager.$adSkipRanges
            .sink { [weak self] v in self?.adSkipRanges = v }
            .store(in: &cancellables)

        audioManager.$adSkipEvent
            .sink { [weak self] v in self?.adSkipEvent = v }
            .store(in: &cancellables)

        // Subscribe to AudioManager's objectWillChange for currentTime and duration updates
        // Throttled to 2Hz. With @Observable, only views that read currentTime/duration re-render.
        audioManager.objectWillChange
            .throttle(for: .milliseconds(500), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in
                self?.syncTimeAndDuration()
                self?.updateCurrentChapter()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: viewContext)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self, let item = currentPlayable as? NSManagedObject else { return }
                let changed = notification.userInfo?[NSUpdatedObjectsKey] as? Set<NSManagedObject> ?? []
                let refreshed = notification.userInfo?[NSRefreshedObjectsKey] as? Set<NSManagedObject> ?? []
                let objects = changed.union(refreshed)
                if objects.contains(item) || ((item as? Episode)?.podcast.map(objects.contains) == true) {
                    updateMiniPlayerIdentity()
                }
            }
            .store(in: &cancellables)

        // Reload bookmarks when any Core Data save touches Bookmark entities.
        // This keeps the bookmark list live when the Watch adds/removes bookmarks in remote mode.
        NotificationCenter.default.publisher(for: Notification.Name.NSManagedObjectContextDidSave)
            .receive(on: RunLoop.main)
            .filter { [weak self] notification in
                guard let self,
                      self.showBookmarks,
                      let context = notification.object as? NSManagedObjectContext,
                      context.persistentStoreCoordinator === self.viewContext.persistentStoreCoordinator else { return false }
                let inserted = notification.userInfo?[NSInsertedObjectsKey] as? Set<NSManagedObject> ?? []
                let deleted  = notification.userInfo?[NSDeletedObjectsKey]  as? Set<NSManagedObject> ?? []
                return inserted.union(deleted).contains { $0.entity.name == "Bookmark" }
            }
            .sink { [weak self] _ in self?.loadBookmarks() }
            .store(in: &cancellables)

        // Update auto-bookmark whenever AudioManager persists playback position
        // (pause, stop, or periodic 5-second save).
        NotificationCenter.default.publisher(for: .playbackPositionDidPersist)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.upsertAutoBookmark() }
            .store(in: &cancellables)
    }

    private func syncTimeAndDuration() {
        currentTime = audioManager.currentTime
        duration = audioManager.duration
    }

    private func updateMiniPlayerIdentity() {
        miniPlayerTitle = currentPlayable?.playableTitle ?? "Unknown Title"
        miniPlayerPublishedDate = (currentPlayable as? Episode)?.pubDate
        let author = currentPlayable?.playableAuthor ?? ""
        miniPlayerSecondaryLabel = author.isEmpty ? (currentPlayable?.playableType.rawValue ?? "Audio") : author
        miniPlayerFavoritePodcast = (currentPlayable as? Episode)?.podcast?.isFavorite == true
    }

    private func updateArtwork() {
        artworkTask?.cancel()

        let loader = PlayerArtworkLoader.forPlayable(currentPlayable)
        let playableId = currentPlayable?.playableId

        artworkImage = nil
        accentColor = baseAccent

        guard let loader else {
            artworkTask = nil
            return
        }

        // Show whatever is already decoded at once (episode art, else show art).
        if let cached = loader.cachedArtwork(fallbackAccent: baseAccent) {
            PerformanceLogger.shared.recordPodcastStartupStage("player_artwork_cache_hit", playableId: playableId)
            artworkImage = cached.0
            accentColor = cached.1
            PerformanceLogger.shared.recordPodcastStartupStage("player_artwork_ready", playableId: playableId)
            if loader.cachedArtworkIsFinal(fallbackAccent: baseAccent) {
                artworkTask = nil
                return
            }
        } else {
            PerformanceLogger.shared.recordPodcastStartupStage("player_artwork_cache_miss", playableId: playableId)
        }

        let fallbackAccent = baseAccent
        artworkTask = Task { @MainActor [weak self] in
            await loader.load(fallbackAccent: fallbackAccent) { [weak self] image, color in
                guard let self, !Task.isCancelled,
                      self.currentPlayable?.playableId == playableId else { return }
                let isFirstImage = self.artworkImage == nil
                self.artworkImage = image
                self.accentColor = color
                if isFirstImage {
                    PerformanceLogger.shared.recordPodcastStartupStage("player_artwork_ready", playableId: playableId)
                }
            }
        }
    }

    @discardableResult
    func retryLoad() async -> Bool {
        guard let audiobook = currentAudiobook else { return false }
        return await loadAudiobook(audiobook)
    }

    @discardableResult
    func loadAudiobook(_ audiobook: Audiobook, startFromBeginning: Bool = false) async -> Bool {
        isLoading = true
        error = nil
        let result = await audioManager.loadAudiobook(audiobook, startFromBeginning: startFromBeginning)

        switch result {
        case .success:
            syncTimeAndDuration()
            NotificationCenter.default.post(name: .audiobookChanged, object: audiobook, userInfo: nil)
            loadBookmarks()
            isLoading = false
            return true
        case .failure(let audioError):
            error = audioError
            isLoading = false
            return false
        }
    }

    @discardableResult
    func loadPlayable(_ playable: Playable) async -> Bool {
        if !isPlaylistManagedLoad {
            playlistPlaybackContext = nil
        }
        isLoading = true
        error = nil

        let result = await audioManager.loadPlayable(playable)

        switch result {
        case .success:
            syncTimeAndDuration()
            if !isPlaylistManagedLoad { adoptSuggestedPlaylistContext(for: playable) }
            if let audiobook = playable as? Audiobook {
                currentAudiobook = audiobook
                NotificationCenter.default.post(name: .audiobookChanged, object: audiobook, userInfo: nil)
                if audiobook.externalLink != nil {
                    // Offer (never auto-apply) a newer spot saved by another Storyteller app.
                    Task { await StorytellerProgressBridge.shared.checkRemotePosition(for: audiobook) }
                }
                loadBookmarks()
            } else {
                currentAudiobook = nil
                if let episode = playable as? Episode, PinePodsAccountStore.shared.isConnected,
                   episode.podcast?.pinepodsLink != nil {
                    // Take a newer spot from a linked PinePods account; bounded and never blocks playback.
                    Task { await PinePodsSyncBridge.shared.checkBeforePlaying(episode) }
                }
                loadBookmarks()
            }
            isLoading = false
            return true
        case .failure(let audioError):
            error = audioError
            isLoading = false
            return false
        }
    }

    /// Resolve a fresh Core Data reference, then load through the correct type-specific path.
    /// Returns `true` on success so callers can gate presentation on the result.
    func loadFresh(_ playable: any Playable, startFromBeginning: Bool = false) async -> Bool {
        if !isPlaylistManagedLoad { playlistPlaybackContext = nil }
        let fresh = resolveFreshPlayable(playable) ?? playable
        ItemSwitchTiming.shared.begin(fresh)
        let didLoad: Bool
        if let audiobook = fresh as? Audiobook {
            didLoad = await loadAudiobook(audiobook, startFromBeginning: startFromBeginning)
        } else {
            didLoad = await loadPlayable(fresh)
        }
        ItemSwitchTiming.shared.shown(fresh.playableId, success: didLoad)
        return didLoad
    }

    /// Re-fetch the managed object from Core Data before loading playback.
    /// Prevents stale in-memory references from feeding outdated URLs/state to AVPlayer.
    func loadFreshPlayable(_ playable: any Playable) {
        let resolved = resolveFreshPlayable(playable) ?? playable
        ItemSwitchTiming.shared.begin(resolved)
        Task { @MainActor in
            let didLoad = await self.loadPlayable(resolved)
            ItemSwitchTiming.shared.shown(resolved.playableId, success: didLoad)
        }
    }

    /// Load a fresh playable and only play if the load succeeds.
    /// Prevents playing stale audio when the UI updates to a new item but the player fails to load.
    func loadFreshAndPlay(_ playable: any Playable, interactionId: UUID? = nil) {
        playlistPlaybackContext = nil
        StartupResponsivenessTracker.shared.markFirstInteractionAccepted(source: "playable_tap")

        let traceID = interactionId ?? PerformanceLogger.shared.startInteraction(
            .episodeSelect,
            metadata: ["playableType": playable.playableType.rawValue]
        )
        if interactionId == nil {
            PerformanceLogger.shared.recordStage(traceID, stageName: "tap_received")
        }

        let freshPlayable = resolveFreshPlayable(playable) ?? playable
        ItemSwitchTiming.shared.begin(freshPlayable)
        Task { @MainActor in
            PerformanceLogger.shared.recordStage(traceID, stageName: "fresh_playable_resolved")
            PerformanceLogger.shared.recordPodcastStartupStage("fresh_playable_resolved", playableId: freshPlayable.playableId)

            let didLoad = await self.loadPlayable(freshPlayable)
            ItemSwitchTiming.shared.shown(freshPlayable.playableId, success: didLoad)
            if didLoad {
                PerformanceLogger.shared.recordStage(traceID, stageName: "current_playable_published")
                PerformanceLogger.shared.recordPodcastStartupStage("current_playable_published", playableId: freshPlayable.playableId)
                self.play(interactionId: traceID)
            } else {
                PerformanceLogger.shared.endInteraction(traceID)
            }
        }
    }

    func play(interactionId: UUID? = nil) {
        PerformanceLogger.shared.recordStage(interactionId, stageName: "viewmodel_play")
        audioManager.play(interactionId: interactionId)
    }

    func pause(interactionId: UUID? = nil) {
        PerformanceLogger.shared.recordStage(interactionId, stageName: "viewmodel_pause")
        audioManager.pause(interactionId: interactionId)
    }

    func stop() {
        playlistPlaybackContext = nil
        audioManager.stop()
    }

    /// - Parameter userInitiated: `true` for a manual scrub/jump from the UI. When set, the
    ///   current live auto-bookmark is frozen as a recovery point before the seek, so the user
    ///   can return to where they were before they moved.
    func seek(to time: TimeInterval, interactionId: UUID? = nil, userInitiated: Bool = false) {
        PerformanceLogger.shared.recordStage(interactionId, stageName: "viewmodel_seek")
        #if DEBUG
        print("🎯 PlayerViewModel seeking to: \(time) seconds")
        #endif
        if userInitiated {
            freezeAutoBookmark(reason: "manual seek")
        }
        audioManager.seek(to: time, interactionId: interactionId)
    }

    func undoAdSkip() {
        audioManager.undoAdSkip()
    }

    func skipForward(interactionId: UUID? = nil) {
        PerformanceLogger.shared.recordStage(interactionId, stageName: "viewmodel_skip_forward")
        audioManager.skipForward(interactionId: interactionId)
    }

    func skipBackward(interactionId: UUID? = nil) {
        PerformanceLogger.shared.recordStage(interactionId, stageName: "viewmodel_skip_backward")
        audioManager.skipBackward(interactionId: interactionId)
    }

    func setVolume(_ value: Double) {
        audioManager.setVolume(value)
    }

    private func resolveFreshPlayable(_ playable: any Playable) -> (any Playable)? {
        guard let managedObject = playable as? NSManagedObject else {
            return nil
        }

        let objectID = managedObject.objectID
        return try? viewContext.existingObject(with: objectID) as? (any Playable)
    }

    // MARK: - Advanced Audio Features

    func setPlaybackRate(_ rate: Float) {
        audioManager.setPlaybackRate(rate)
    }

    func startSleepTimer(minutes: Int) {
        audioManager.startSleepTimer(minutes: minutes)
    }

    func restoreSleepTimer(remaining: TimeInterval) {
        audioManager.restoreSleepTimer(remaining: remaining)
    }

    func stopSleepTimer() {
        audioManager.stopSleepTimer()
    }

    func getSleepTimerOptions() -> [Int] {
        return audioManager.getSleepTimerOptions()
    }

    var formattedSleepTimer: String {
        let minutes = Int(sleepTimerRemaining) / 60
        let seconds = Int(sleepTimerRemaining) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    // MARK: - Siri Shortcuts

    func donateShortcuts() {
        SiriShortcutsManager.shared.donateShortcuts()
    }

    var formattedCurrentTime: String {
        formatTime(currentTime)
    }

    var formattedDuration: String {
        formatTime(duration)
    }

    // Remaining time (time left) formatted as H:MM:SS or M:SS
    var formattedTimeRemaining: String {
        let remaining = max(0, duration - currentTime)
        return formatTime(remaining)
    }



    func formatTime(_ time: TimeInterval) -> String {
        let hours = Int(time) / 3600
        let minutes = Int(time) / 60 % 60
        let seconds = Int(time) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }

    // MARK: - Bookmark Management

    func addBookmark(title: String? = nil, interactionId: UUID? = nil) {
        PerformanceLogger.shared.recordStage(interactionId, stageName: "add_bookmark_start")

        let isAudiobook = currentAudiobook != nil
        let isEpisode = currentPlayable is Episode
        guard isAudiobook || isEpisode else {
            PerformanceLogger.shared.endInteraction(interactionId)
            return
        }

        let context = viewContext
        PerformanceLogger.shared.recordStage(interactionId, stageName: "got_view_context")

        guard let entity = NSEntityDescription.entity(forEntityName: "Bookmark", in: context) else {
            PerformanceLogger.shared.endInteraction(interactionId)
            return
        }
        PerformanceLogger.shared.recordStage(interactionId, stageName: "got_entity_description")

        let bm = NSManagedObject(entity: entity, insertInto: context)
        let bookmarkId = UUID()
        bm.setValue(bookmarkId, forKey: "id")
        bm.setValue(title ?? "Bookmark at \(formatTime(currentTime))", forKey: "title")
        bm.setValue(currentTime, forKey: "position")
        let created = Date()
        bm.setValue(created, forKey: "createdDate")
        if let audiobook = currentAudiobook {
            bm.setValue(audiobook, forKey: "audiobook")
        } else if let episode = currentPlayable as? Episode {
            bm.setValue(episode, forKey: "episode")
        }

        PerformanceLogger.shared.recordStage(interactionId, stageName: "bookmark_object_created")

        do {
            try context.save()
            PerformanceLogger.shared.recordStage(interactionId, stageName: "core_data_save_completed")
            #if DEBUG
            print("📌 Saved bookmark at \(formatTime(currentTime))")
            #endif
        } catch {
            #if DEBUG
            print("❌ Failed to save bookmark: \(error.localizedDescription)")
            #endif
            PerformanceLogger.shared.endInteraction(interactionId)
            return
        }

        // Update in-memory list for UI
        let record = BookmarkRecord(id: bookmarkId, timestamp: currentTime, title: title ?? "Bookmark at \(formatTime(currentTime))", createdAt: created)
        bookmarks.append(record)
        bookmarks.sort { $0.timestamp < $1.timestamp }

        PerformanceLogger.shared.recordStage(interactionId, stageName: "ui_list_updated")

        // Notify connectivity layer so the Watch stays in sync with new bookmarks (audiobooks only)
        if let audiobook = currentAudiobook {
            NotificationCenter.default.post(name: .audiobookChanged, object: audiobook, userInfo: nil)
        }

        PerformanceLogger.shared.recordStage(interactionId, stageName: "notification_posted")
        PerformanceLogger.shared.endInteraction(interactionId)
    }

    func deleteBookmark(at index: Int) {
        guard index >= 0 && index < bookmarks.count else { return }
        deleteBookmark(id: bookmarks[index].id)
    }

    func deleteBookmark(id: UUID) {
        // If this was the live auto-bookmark, forget it so the next upsert starts fresh.
        if id == liveAutoBookmarkID {
            liveAutoBookmarkID = nil
            lastAutoBookmarkPosition = -1
        }
        bookmarks.removeAll { $0.id == id }

        // Delete from Core Data
        let request = NSFetchRequest<NSManagedObject>(entityName: "Bookmark")
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        do {
            if let bm = try viewContext.fetch(request).first {
                viewContext.delete(bm)
                try viewContext.save()
                #if DEBUG
                print("🗑️ Deleted bookmark id=\(id)")
                #endif
            }
        } catch {
            #if DEBUG
            print("❌ Failed to delete bookmark: \(error.localizedDescription)")
            #endif
        }

        // Keep the Watch in sync when a manual bookmark is removed (audiobooks only).
        if let audiobook = currentAudiobook {
            NotificationCenter.default.post(name: .audiobookChanged, object: audiobook, userInfo: nil)
        }
    }

    func jumpToBookmark(_ bookmark: BookmarkRecord) {
        seek(to: bookmark.timestamp)
        showBookmarks = false
        #if DEBUG
        print("Jumped to bookmark at \(formatTime(bookmark.timestamp))")
        #endif
    }

    // MARK: - Auto-Bookmark (Position Safety Net)

    /// Updates the "live" auto-bookmark for the current audiobook/episode in place.
    /// Called on pause, stop, and periodically during playback so the user always
    /// has a recoverable "last played" position even if Core Data position is lost.
    ///
    /// This maintains a rolling window of up to `autoBookmarkMaxCount` auto-bookmarks:
    /// the live slot tracks the current position, and older frozen slots (created by
    /// `freezeAutoBookmark(reason:)` before a manual scrub) are kept as recovery points.
    func upsertAutoBookmark() {
        guard currentTime > 0, let target = autoBookmarkTarget() else { return }

        // Skip no-op writes: if the live slot already reflects this position, do nothing.
        if liveAutoBookmarkID != nil,
           abs(currentTime - lastAutoBookmarkPosition) < Self.autoBookmarkMinDelta {
            return
        }

        // Claim the live slot optimistically; the background write either updates it or
        // creates it with this id. Writes run in order on one serial context.
        let liveID = liveAutoBookmarkID ?? UUID()
        let position = currentTime
        let title = "Last Played – \(formatTime(position))"
        liveAutoBookmarkID = liveID
        lastAutoBookmarkPosition = position

        performAutoBookmarkWrite { context in
            try Self.writeLiveAutoBookmark(
                id: liveID, position: position, title: title, date: Date(), target: target, in: context
            )
            Self.pruneAutoBookmarks(
                in: context, target: target, keeping: Self.autoBookmarkMaxCount, protecting: liveID
            )
        }
    }

    /// Freezes the current live auto-bookmark as a recovery point and starts a fresh
    /// live slot on the next upsert. Called right before a manual scrub/jump so the
    /// user can return to "where they were before they moved." Prunes to the cap.
    func freezeAutoBookmark(reason: String) {
        guard let target = autoBookmarkTarget() else { return }
        // Nothing to freeze if there is no live slot yet.
        guard liveAutoBookmarkID != nil else { return }

        liveAutoBookmarkID = nil
        lastAutoBookmarkPosition = -1

        performAutoBookmarkWrite { context in
            Self.pruneAutoBookmarks(
                in: context, target: target, keeping: Self.autoBookmarkMaxCount, protecting: nil
            )
        }

        #if DEBUG
        print("🧊 Auto-bookmark frozen (\(reason))")
        #endif
    }

    /// The audiobook/episode auto-bookmarks belong to, as permanent object ids so the
    /// background context can resolve them.
    private func autoBookmarkTarget() -> AutoBookmarkTarget? {
        let object: NSManagedObject
        if let audiobook = currentAudiobook {
            object = audiobook
        } else if let episode = currentPlayable as? Episode {
            object = episode
        } else {
            return nil
        }
        if object.objectID.isTemporaryID {
            try? viewContext.obtainPermanentIDs(for: [object])
        }
        guard !object.objectID.isTemporaryID else { return nil }
        return AutoBookmarkTarget(objectID: object.objectID, isAudiobook: currentAudiobook != nil)
    }

    /// Runs `work` on the serial auto-bookmark context (never on the main thread), then
    /// refreshes the on-screen bookmark list if — and only if — the bookmark sheet is open.
    private func performAutoBookmarkWrite(_ work: @escaping @Sendable (NSManagedObjectContext) throws -> Void) {
        let context = autoBookmarkContext()
        let logger = saveLogger
        context.perform {
            do {
                try work(context)
            } catch {
                logger.error("Auto-bookmark write failed: \(error.localizedDescription)")
            }
            context.reset()
            Task { @MainActor [weak self] in
                guard let self, self.showBookmarks else { return }
                self.loadBookmarks()
            }
        }
    }

    private func autoBookmarkContext() -> NSManagedObjectContext {
        if let context = autoBookmarkBackgroundContext { return context }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = viewContext.persistentStoreCoordinator
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        context.name = "auto-bookmark"
        autoBookmarkBackgroundContext = context
        return context
    }

    /// Inserts the live slot (when `id` doesn't exist yet) or updates it in place.
    nonisolated private static func writeLiveAutoBookmark(
        id: UUID, position: TimeInterval, title: String, date: Date,
        target: AutoBookmarkTarget, in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "Bookmark")
        request.predicate = NSPredicate(
            format: "id == %@ AND note == %@", id as CVarArg, autoBookmarkNoteSentinel
        )
        request.fetchLimit = 1

        let live: NSManagedObject
        if let existing = try context.fetch(request).first {
            live = existing
        } else {
            // Start a fresh live slot (first play, or the previous one was frozen).
            guard let entity = NSEntityDescription.entity(forEntityName: "Bookmark", in: context),
                  let parent = try? context.existingObject(with: target.objectID) else { return }
            live = NSManagedObject(entity: entity, insertInto: context)
            live.setValue(id, forKey: "id")
            live.setValue(autoBookmarkNoteSentinel, forKey: "note")
            live.setValue(parent, forKey: target.isAudiobook ? "audiobook" : "episode")
        }

        live.setValue(position, forKey: "position")
        live.setValue(date, forKey: "createdDate")
        live.setValue(title, forKey: "title")
        try context.save()
    }

    /// Keeps only the newest `keeping` auto-bookmarks for the target (by createdDate),
    /// deleting the rest. The `protecting` id (the live slot) is never deleted.
    nonisolated private static func pruneAutoBookmarks(
        in context: NSManagedObjectContext, target: AutoBookmarkTarget, keeping: Int, protecting: UUID?
    ) {
        guard let parent = try? context.existingObject(with: target.objectID) else { return }
        let request = NSFetchRequest<NSManagedObject>(entityName: "Bookmark")
        request.predicate = NSPredicate(
            format: "note == %@ AND \(target.isAudiobook ? "audiobook" : "episode") == %@",
            autoBookmarkNoteSentinel, parent
        )
        request.sortDescriptors = [NSSortDescriptor(key: "createdDate", ascending: false)]

        do {
            let all = try context.fetch(request)
            guard all.count > keeping else { return }
            // The live slot always counts toward the cap and is never deleted here.
            var slotsRemaining = protecting != nil ? keeping - 1 : keeping
            var didDelete = false
            for obj in all {
                let objID = obj.value(forKey: "id") as? UUID
                if objID == protecting { continue }
                if slotsRemaining > 0 {
                    slotsRemaining -= 1
                } else {
                    context.delete(obj)
                    didDelete = true
                }
            }
            if didDelete { try context.save() }
        } catch {
            #if DEBUG
            print("❌ Failed to prune auto-bookmarks: \(error.localizedDescription)")
            #endif
        }
    }

    // MARK: - Chapter Management

    var currentChapter: ChapterInfo? {
        guard !chapters.isEmpty, currentChapterIndex >= 0, currentChapterIndex < chapters.count else {
            return nil
        }
        return chapters[currentChapterIndex]
    }

    var hasPreviousChapter: Bool {
        return currentChapterIndex > 0
    }

    var hasNextChapter: Bool {
        return currentChapterIndex < chapters.count - 1
    }

    func previousChapter() {
        guard hasPreviousChapter else { return }
        currentChapterIndex -= 1
        let chapter = chapters[currentChapterIndex]
        seek(to: chapter.timestamp)
        #if DEBUG
        print("Jumped to previous chapter: \(currentChapterIndex + 1)")
        #endif
    }

    func nextChapter() {
        guard hasNextChapter else { return }
        currentChapterIndex += 1
        let chapter = chapters[currentChapterIndex]
        seek(to: chapter.timestamp)
        #if DEBUG
        print("Jumped to next chapter: \(currentChapterIndex + 1)")
        #endif
    }

    func jumpToChapter(index: Int) {
        guard index >= 0 && index < chapters.count else {
            #if DEBUG
            print("❌ Invalid chapter index: \(index) (total chapters: \(chapters.count))")
            #endif
            return
        }
        currentChapterIndex = index
        let chapter = chapters[index]
        #if DEBUG
        print("📖 Jumping to chapter \(index + 1): '\(chapter.title ?? "Untitled")' at \(chapter.timestamp)s")
        #endif
        seek(to: chapter.timestamp)
        #if DEBUG
        print("✅ Jumped to chapter \(index + 1): \(chapter.title ?? "Untitled")")
        #endif
    }

    func updateCurrentChapter() {
        currentChapterIndex = PlaybackSectionTimeline.index(at: currentTime, in: playbackSections) ?? 0
    }

    var currentPlaybackSection: PlaybackSection {
        if let index = PlaybackSectionTimeline.index(at: currentTime, in: playbackSections) {
            return playbackSections[index]
        }
        return PlaybackSection(start: 0, end: duration.isFinite ? max(0, duration) : 0, title: "", kind: .item)
    }

    var sectionProgress: Double { currentPlaybackSection.progress(at: currentTime) }

    var sectionLabel: String {
        guard !playbackSections.isEmpty else { return "Playback" }
        return "\(currentPlaybackSection.kind.rawValue) \(currentChapterIndex + 1) of \(playbackSections.count)"
    }

    var sectionNavigationTitle: String {
        if playbackSections.allSatisfy({ $0.kind == .chapter }) { return "Chapters" }
        return playbackSections.allSatisfy { $0.kind == .segment } ? "Segments" : "Chapters & Segments"
    }

    // MARK: - Load persisted bookmarks
    func loadBookmarks() {
        let request = NSFetchRequest<NSManagedObject>(entityName: "Bookmark")

        if let audiobook = currentAudiobook {
            request.predicate = NSPredicate(format: "audiobook == %@", audiobook)
        } else if let episode = currentPlayable as? Episode {
            request.predicate = NSPredicate(format: "episode == %@", episode)
        } else {
            bookmarks = []
            return
        }

        request.sortDescriptors = [NSSortDescriptor(key: "position", ascending: true)]

        do {
            let results = try viewContext.fetch(request)
            let mapped = results.compactMap { obj -> BookmarkRecord? in
                let id = (obj.value(forKey: "id") as? UUID) ?? UUID()
                let pos = (obj.value(forKey: "position") as? Double) ?? 0
                let title = obj.value(forKey: "title") as? String
                let created = (obj.value(forKey: "createdDate") as? Date) ?? Date()
                let isAuto = (obj.value(forKey: "note") as? String) == Self.autoBookmarkNoteSentinel
                return BookmarkRecord(id: id, timestamp: pos, title: title, createdAt: created, isAutoBookmark: isAuto)
            }
            bookmarks = mapped
        } catch {
            #if DEBUG
            print("❌ Failed to load bookmarks: \(error.localizedDescription)")
            #endif
            bookmarks = []
        }
    }

    // MARK: - Playlist Playback

    @discardableResult
    func playPlaylist(_ playlist: Playlist, fromBeginning: Bool = false) async -> Bool {
        if playlist.isSmartPlaylist {
            return await playSmartPlaylist(playlist, fromBeginning: fromBeginning, sleepTimerRemaining: nil)
        }

        guard let startItem = resolveStartItem(for: playlist, fromBeginning: fromBeginning) else {
            return false
        }
        return await playPlaylistItem(startItem, in: playlist, fromBeginning: fromBeginning, sleepTimerRemaining: nil)
    }

    @discardableResult
    func playPlaylist(_ playlist: Playlist, startingAt item: PlaylistItem) async -> Bool {
        await playPlaylistItem(item, in: playlist, fromBeginning: false, sleepTimerRemaining: nil)
    }

    @discardableResult
    func playPlaylist(_ playlist: Playlist, startingAt episode: Episode) async -> Bool {
        guard playlist.isSmartPlaylist else { return false }
        return await playSmartPlaylist(playlist, startingAt: episode, sleepTimerRemaining: nil)
    }

    @discardableResult
    func cuePlaylist(_ playlist: Playlist, startingAt episode: Episode) async -> Bool {
        guard playlist.isSmartPlaylist else { return false }

        let episodes = smartPlayableEpisodes(for: playlist, includeCompleted: true)
        guard let index = episodes.firstIndex(where: { $0.objectID == episode.objectID }) else {
            return false
        }

        playlistPlaybackContext = PlaylistPlaybackContext(
            playlistID: playlist.objectID,
            currentItemID: episodes[index].objectID,
            expandedShowEpisodeIDs: episodes.map(\.objectID),
            currentShowEpisodeIndex: index
        )

        isPlaylistManagedLoad = true
        defer { isPlaylistManagedLoad = false }
        return await loadPlayable(episodes[index])
    }

    fileprivate func handlePlaylistCompletion(notification: Notification) async -> PlaylistPlaybackDisposition {
        guard let context = playlistPlaybackContext else { return .notHandled }
        if UserDefaults.standard.bool(forKey: AppPreferenceKey.playlistAutoAdvanceEnabled),
           await advancePlaylist(from: context, notification: notification) == .advanced {
            return .advanced
        }
        // Nothing started on its own: offer the following entry on Home instead.
        recordNextSuggestion(after: context)
        return .notHandled
    }

    /// Test seam: act as if `currentItemID` of `playlist` is playing under playlist playback,
    /// without loading audio.
    func seedPlaylistPlaybackContextForTesting(
        playlist: Playlist,
        currentItemID: NSManagedObjectID,
        expandedEpisodes: [Episode] = [],
        index: Int = 0
    ) {
        playlistPlaybackContext = PlaylistPlaybackContext(
            playlistID: playlist.objectID,
            currentItemID: currentItemID,
            expandedShowEpisodeIDs: expandedEpisodes.map(\.objectID),
            currentShowEpisodeIndex: index
        )
    }

    private func recordNextSuggestion(after context: PlaylistPlaybackContext) {
        let store = suggestionStore
        guard let playlist = try? viewContext.existingObject(with: context.playlistID) as? Playlist,
              let playlistID = playlist.id else { return }
        if let next = PlaylistNextEntryResolver.nextUnfinishedEpisode(
            in: playlist,
            currentItemID: context.currentItemID,
            expandedEpisodeIDs: context.expandedShowEpisodeIDs,
            currentEpisodeIndex: context.currentShowEpisodeIndex
        ) {
            store.save(NextInPlaylistSuggestion(
                playlistID: playlistID, itemID: next.playableId, kind: .episode, createdAt: Date()
            ))
        } else {
            store.clear(ifPlaylistID: playlistID)
        }
    }

    /// A suggested item started from outside playlist playback (Home row, Details, ...) joins its
    /// playlist, so finishing it suggests the following entry. The suggestion is consumed.
    func adoptSuggestedPlaylistContext(for playable: Playable) {
        let store = suggestionStore
        guard let suggestion = store.load(), suggestion.kind == .episode,
              suggestion.itemID == playable.playableId else { return }
        store.clear()
        guard let episode = playable as? Episode else { return }
        let request: NSFetchRequest<Playlist> = Playlist.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", suggestion.playlistID as CVarArg)
        request.fetchLimit = 1
        guard let playlist = try? viewContext.fetch(request).first else { return }

        if playlist.isSmartPlaylist {
            let episodes = smartPlayableEpisodes(for: playlist, includeCompleted: true)
            guard let index = episodes.firstIndex(where: { $0.objectID == episode.objectID }) else { return }
            playlistPlaybackContext = PlaylistPlaybackContext(
                playlistID: playlist.objectID,
                currentItemID: episode.objectID,
                expandedShowEpisodeIDs: episodes.map(\.objectID),
                currentShowEpisodeIndex: index
            )
            return
        }
        for item in playlist.orderedItems {
            if item.episode?.objectID == episode.objectID {
                playlistPlaybackContext = PlaylistPlaybackContext(playlistID: playlist.objectID, currentItemID: item.objectID)
                return
            }
            if item.resolvedKind == .podcast, item.podcast?.objectID == episode.podcast?.objectID {
                var episodes = playableEpisodes(for: item, includeCompleted: false)
                var index = episodes.firstIndex(where: { $0.objectID == episode.objectID })
                if index == nil {
                    episodes = playableEpisodes(for: item, includeCompleted: true)
                    index = episodes.firstIndex(where: { $0.objectID == episode.objectID })
                }
                guard let index else { return }
                playlistPlaybackContext = PlaylistPlaybackContext(
                    playlistID: playlist.objectID,
                    currentItemID: item.objectID,
                    expandedShowEpisodeIDs: episodes.map(\.objectID),
                    currentShowEpisodeIndex: index
                )
                return
            }
        }
    }

    private func advancePlaylist(from context: PlaylistPlaybackContext, notification: Notification) async -> PlaylistPlaybackDisposition {
        let remaining = notification.userInfo?[PlaybackCompletionUserInfoKey.sleepTimerRemaining] as? TimeInterval

        guard let playlist = try? viewContext.existingObject(with: context.playlistID) as? Playlist else {
            playlistPlaybackContext = nil
            return .notHandled
        }

        if playlist.isSmartPlaylist {
            var nextIndex = context.currentShowEpisodeIndex + 1
            while nextIndex < context.expandedShowEpisodeIDs.count {
                defer { nextIndex += 1 }
                guard let episode = try? viewContext.existingObject(with: context.expandedShowEpisodeIDs[nextIndex]) as? Episode else {
                    continue
                }
                playlistPlaybackContext?.currentShowEpisodeIndex = nextIndex
                if await loadPlaylistEpisode(episode, sleepTimerRemaining: remaining) {
                    return .advanced
                }
            }
            playlistPlaybackContext = nil
            return .notHandled
        }

        if !context.expandedShowEpisodeIDs.isEmpty {
            let nextShowIndex = context.currentShowEpisodeIndex + 1
            if nextShowIndex < context.expandedShowEpisodeIDs.count,
               let episode = try? viewContext.existingObject(with: context.expandedShowEpisodeIDs[nextShowIndex]) as? Episode {
                playlistPlaybackContext?.currentShowEpisodeIndex = nextShowIndex
                return await loadPlaylistEpisode(episode, sleepTimerRemaining: remaining) ? .advanced : .notHandled
            }
        }

        let items = playlist.orderedItems
        guard let currentIndex = items.firstIndex(where: { $0.objectID == context.currentItemID }) else {
            playlistPlaybackContext = nil
            return .notHandled
        }

        for nextItem in items.dropFirst(currentIndex + 1) {
            if await playPlaylistItem(nextItem, in: playlist, fromBeginning: false, sleepTimerRemaining: remaining) {
                return .advanced
            }
        }

        playlistPlaybackContext = nil
        return .notHandled
    }

    func handlePlaylistCompletionNotification(_ notification: Notification) async -> Bool {
        await handlePlaylistCompletion(notification: notification) == .advanced
    }

    private func resolveStartItem(for playlist: Playlist, fromBeginning: Bool) -> PlaylistItem? {
        let items = playlist.orderedItems
        if fromBeginning {
            return items.first(where: { playableEpisodes(for: $0, includeCompleted: true).isEmpty == false })
        }

        if let unfinished = items.first(where: { item in
            let episodes = playableEpisodes(for: item, includeCompleted: false)
            return !episodes.isEmpty
        }) {
            return unfinished
        }

        return items.first(where: { playableEpisodes(for: $0, includeCompleted: true).isEmpty == false })
    }

    private func playSmartPlaylist(
        _ playlist: Playlist,
        fromBeginning: Bool,
        sleepTimerRemaining: TimeInterval?
    ) async -> Bool {
        let includeCompleted = fromBeginning || smartPlayableEpisodes(for: playlist, includeCompleted: false).isEmpty
        let episodes = smartPlayableEpisodes(for: playlist, includeCompleted: includeCompleted)
        guard let episode = episodes.first else { return false }
        if fromBeginning || includeCompleted {
            episode.currentTime = 0
            saveViewContext(reason: "smartPlaylistRestart")
        }
        return await playSmartEpisode(
            episode,
            in: playlist,
            sequence: episodes,
            currentIndex: 0,
            sleepTimerRemaining: sleepTimerRemaining
        )
    }

    private func playSmartPlaylist(
        _ playlist: Playlist,
        startingAt episode: Episode,
        sleepTimerRemaining: TimeInterval?
    ) async -> Bool {
        let episodes = smartPlayableEpisodes(for: playlist, includeCompleted: true)
        guard let index = episodes.firstIndex(where: { $0.objectID == episode.objectID }) else {
            return false
        }
        return await playSmartEpisode(
            episodes[index],
            in: playlist,
            sequence: episodes,
            currentIndex: index,
            sleepTimerRemaining: sleepTimerRemaining
        )
    }

    private func playSmartEpisode(
        _ episode: Episode,
        in playlist: Playlist,
        sequence: [Episode],
        currentIndex: Int,
        sleepTimerRemaining: TimeInterval?
    ) async -> Bool {
        playlistPlaybackContext = PlaylistPlaybackContext(
            playlistID: playlist.objectID,
            currentItemID: episode.objectID,
            expandedShowEpisodeIDs: sequence.map(\.objectID),
            currentShowEpisodeIndex: currentIndex
        )
        return await loadPlaylistEpisode(episode, sleepTimerRemaining: sleepTimerRemaining)
    }

    private func playPlaylistItem(
        _ item: PlaylistItem,
        in playlist: Playlist,
        fromBeginning: Bool,
        sleepTimerRemaining: TimeInterval?
    ) async -> Bool {
        switch item.resolvedKind {
        case .episode:
            guard let episode = item.episode else { return false }
            if fromBeginning {
                episode.currentTime = 0
                saveViewContext(reason: "playlistItemRestart")
            }
            playlistPlaybackContext = PlaylistPlaybackContext(
                playlistID: playlist.objectID,
                currentItemID: item.objectID
            )
            return await loadPlaylistEpisode(episode, sleepTimerRemaining: sleepTimerRemaining)
        case .podcast:
            let includeCompleted = fromBeginning || playableEpisodes(for: item, includeCompleted: false).isEmpty
            let episodes = playableEpisodes(for: item, includeCompleted: includeCompleted)
            guard let episode = episodes.first else { return false }
            if fromBeginning || includeCompleted {
                episode.currentTime = 0
                saveViewContext(reason: "playlistShowRestart")
            }
            playlistPlaybackContext = PlaylistPlaybackContext(
                playlistID: playlist.objectID,
                currentItemID: item.objectID,
                expandedShowEpisodeIDs: episodes.map(\.objectID),
                currentShowEpisodeIndex: 0
            )
            return await loadPlaylistEpisode(episode, sleepTimerRemaining: sleepTimerRemaining)
        case .invalid:
            return false
        }
    }

    private func playableEpisodes(for item: PlaylistItem, includeCompleted: Bool) -> [Episode] {
        PlaylistNextEntryResolver.playableEpisodes(for: item, includeCompleted: includeCompleted)
    }

    private func smartPlayableEpisodes(for playlist: Playlist, includeCompleted: Bool) -> [Episode] {
        let episodes = playlist.resolvedSmartEpisodes()
            .filter(\.isPlayable)
        return includeCompleted ? episodes : episodes.filter { !$0.isPlayed }
    }

    private func loadPlaylistEpisode(_ episode: Episode, sleepTimerRemaining: TimeInterval?) async -> Bool {
        isPlaylistManagedLoad = true
        defer { isPlaylistManagedLoad = false }
        let didLoad = await loadPlayable(episode)
        if didLoad {
            if let sleepTimerRemaining, sleepTimerRemaining > 0 {
                restoreSleepTimer(remaining: sleepTimerRemaining)
            }
            play()
        }
        return didLoad
    }
}
