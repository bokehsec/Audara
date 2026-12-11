//
//  HomeViewModel.swift
//  Audara
//
//  Unified home feed: Continue Listening + On Deck + Library counts
//

import Foundation
import CoreData
import Combine
import os

private let logHome = Logger(subsystem: "com.audara.app", category: "home")

enum NewEpisodesPolicy {
    static let recentReleaseWindowDays = 7

    static func cutoffDate(referenceDate: Date = Date()) -> Date {
        Calendar.current.date(byAdding: .day, value: -recentReleaseWindowDays, to: referenceDate) ?? .distantPast
    }

    static func recentUnplayedPredicate(referenceDate: Date = Date()) -> NSPredicate {
        NSPredicate(
            format: "isNew == YES AND isPlayed == NO AND pubDate >= %@",
            cutoffDate(referenceDate: referenceDate) as NSDate
        )
    }

    static func isRecentRelease(_ episode: Episode, referenceDate: Date = Date()) -> Bool {
        guard let pubDate = episode.pubDate else { return false }
        return pubDate >= cutoffDate(referenceDate: referenceDate)
    }

    static func isRecentRelease(_ episode: Episode, cutoffDate: Date) -> Bool {
        guard let pubDate = episode.pubDate else { return false }
        return pubDate >= cutoffDate
    }
}

enum HomeFeedPolicy {
    static let continueListeningLimit = 10
    static let audiobookContinueListeningWindowDays = 30
    static let podcastContinueListeningWindowDays = 7

    static func continueListeningObjectIDs(
        in context: NSManagedObjectContext,
        referenceDate: Date = Date()
    ) throws -> [NSManagedObjectID] {
        let audiobookCutoff = Calendar.current.date(
            byAdding: .day,
            value: -audiobookContinueListeningWindowDays,
            to: referenceDate
        ) ?? .distantPast
        let episodeCutoff = Calendar.current.date(
            byAdding: .day,
            value: -podcastContinueListeningWindowDays,
            to: referenceDate
        ) ?? .distantPast

        let audiobookRequest: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        audiobookRequest.predicate = NSPredicate(format: "currentTime > 0 AND isCompleted == NO")
        audiobookRequest.sortDescriptors = [NSSortDescriptor(keyPath: \Audiobook.lastPlayedDate, ascending: false)]
        audiobookRequest.fetchLimit = 20

        let episodeRequest: NSFetchRequest<Episode> = Episode.fetchRequest()
        episodeRequest.predicate = NSPredicate(
            // A "Remove" from On Deck or Continue Listening (phone or Watch) hides the episode
            // from both lists until it is played again; the Watch payload uses the same rule.
            format: "currentTime > 0 AND isPlayed == NO AND isArchivedFromOnDeck == NO AND (duration == 0 OR currentTime < duration * %f)",
            PlaybackCompletionPolicy.podcastCompletionThreshold
        )
        episodeRequest.sortDescriptors = [NSSortDescriptor(keyPath: \Episode.playedDate, ascending: false)]
        episodeRequest.fetchLimit = 20

        let audiobooks = try context.fetch(audiobookRequest)
        let episodes = try context.fetch(episodeRequest)

        var merged: [(objectID: NSManagedObjectID, lastPlayed: Date)] = []
        merged.reserveCapacity(audiobooks.count + episodes.count)

        for book in audiobooks {
            if let lastPlayed = book.lastPlayedDate {
                guard lastPlayed >= audiobookCutoff else { continue }
                merged.append((book.objectID, lastPlayed))
            } else {
                merged.append((book.objectID, .distantPast))
            }
        }

        for episode in episodes {
            if let lastPlayed = episode.playedDate {
                guard lastPlayed >= episodeCutoff else { continue }
                merged.append((episode.objectID, lastPlayed))
            } else {
                merged.append((episode.objectID, .distantPast))
            }
        }

        merged.sort { $0.lastPlayed > $1.lastPlayed }
        return Array(merged.prefix(continueListeningLimit).map(\.objectID))
    }

    static func visiblePodcastContinueListeningEpisodes(
        in context: NSManagedObjectContext,
        referenceDate: Date = Date()
    ) throws -> [Episode] {
        try continueListeningObjectIDs(in: context, referenceDate: referenceDate).compactMap { objectID in
            try context.existingObject(with: objectID) as? Episode
        }
    }

    static func visiblePodcastContinueListeningEpisodeIDs(
        in context: NSManagedObjectContext,
        referenceDate: Date = Date()
    ) throws -> Set<NSManagedObjectID> {
        Set(
            try visiblePodcastContinueListeningEpisodes(in: context, referenceDate: referenceDate)
                .map(\.objectID)
        )
    }
}

@MainActor
class HomeViewModel: ObservableObject {

    // MARK: - Published Properties

    @Published private(set) var listeningRows: [HomeListeningSnapshot] = []
    @Published private(set) var onDeckRows: [HomeListeningSnapshot] = []
    @Published var audiobookCount: Int = 0
    @Published var podcastCount: Int = 0
    @Published var onDeckPodcastCount: Int = 0
    @Published var isLoaded: Bool = false

    // MARK: - Dependencies

    private let viewContext: NSManagedObjectContext
    private let persistenceController: PersistenceController
    private let podcastService: PodcastService
    private let suggestionStore: NextInPlaylistSuggestionStore
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Work Coalescing

    private var loadTask: Task<Void, Never>?
    private var scheduledLoadTask: Task<Void, Never>?

    // MARK: - Initialization

    init(
        viewContext: NSManagedObjectContext,
        persistenceController: PersistenceController = .shared,
        podcastService: PodcastService? = nil,
        suggestionStore: NextInPlaylistSuggestionStore = .shared
    ) {
        self.viewContext = viewContext
        self.suggestionStore = suggestionStore
        self.persistenceController = persistenceController
        self.podcastService = podcastService ?? PodcastService(persistenceController: persistenceController)
        observePlaybackHistoryChanges()
        observeLibraryChanges()
        observeSuggestionChanges()
    }

    // MARK: - Data Loading

    func scheduleLoadAll(debounce: TimeInterval = 0.3) {
        scheduledLoadTask?.cancel()
        scheduledLoadTask = Task { [weak self] in
            let nanos = UInt64(max(debounce, 0) * 1_000_000_000)
            if nanos > 0 {
                try? await Task.sleep(nanoseconds: nanos)
            }
            guard !Task.isCancelled else { return }
            self?.loadAll()
        }
    }

    func loadAll() {
        loadTask?.cancel()

        let persistenceController = self.persistenceController
        let suggestionStore = self.suggestionStore
        loadTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }

            let snapshot: HomeSnapshot
            do {
                snapshot = try await persistenceController.performBackgroundTask(name: "home-snapshot") { context in
                    try Self.buildSnapshot(in: context, suggestionStore: suggestionStore)
                }
            } catch {
                await MainActor.run {
                    self.listeningRows = []
                    self.onDeckRows = []
                    self.audiobookCount = 0
                    self.podcastCount = 0
                    self.onDeckPodcastCount = 0
                }
                return
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.apply(snapshot: snapshot)
                // Ad skipping follows On Deck: badges and the upgrade pass re-read it.
                if PinePodsAccountStore.shared.isConnected { PinePodsAdSkipCoordinator.shared.homeDidRefresh() }
            }
        }
    }

    /// Merged audiobooks + episodes with playback progress, sorted by lastPlayedDate
    func loadContinueListening() {
        loadAll()
    }

    /// Unplayed new episodes across all subscriptions
    func loadNewEpisodes() {
        loadAll()
    }

    /// Library counts for quick access card
    func loadCounts() {
        loadAll()
    }

    /// Whether the library is completely empty (true first launch, not just loading)
    var isEmpty: Bool {
        isLoaded && audiobookCount == 0 && podcastCount == 0
    }

    /// Whether there are podcast subscriptions
    var hasPodcasts: Bool {
        podcastCount > 0
    }

    /// Whether the first On Deck row is the "Next in <playlist>" suggestion.
    var hasNextSuggestion: Bool {
        onDeckRows.first?.nextInPlaylistName != nil
    }

    /// Whether at least one subscription is configured to contribute to On Deck
    var hasOnDeckPodcasts: Bool {
        onDeckPodcastCount > 0
    }

    /// Resolve managed objects only in response to an action, never while drawing rows.
    func playable(for row: HomeListeningSnapshot) -> (any Playable)? {
        try? viewContext.existingObject(with: row.objectID) as? any Playable
    }

    // MARK: - Mark / Remove Actions

    func markItemAsPlayed(_ item: any Playable) {
        if let episode = item as? Episode {
            do {
                try podcastService.markAsPlayed(episode)
            } catch {
                #if DEBUG
                print("❌ Failed to mark episode as played: \(error.localizedDescription)")
                #endif
            }
        } else if let audiobook = item as? Audiobook {
            audiobook.isCompleted = true
            audiobook.lastPlayedDate = Date()
            audiobook.currentTime = 0
            do { try viewContext.save() } catch { logHome.error("Core Data save failed: \(error)") }
            if audiobook.externalLink != nil {
                StorytellerProgressBridge.shared.recordCompletion(audiobook)
            }
        }
        scheduleLoadAll(debounce: 0.12)
    }

    func removeFromContinueListening(_ item: any Playable) {
        if let episode = item as? Episode {
            // Archive rather than zero the position: the player and position sync
            // (Watch, PinePods) write the position back moments later, which made the
            // row reappear. Archiving also drops it from On Deck, and keeps the position.
            removeOnDeckEpisode(episode)
            return
        }
        if let audiobook = item as? Audiobook {
            audiobook.currentTime = 0
            if AudioManager.shared.currentAudiobook?.objectID == audiobook.objectID {
                AudioManager.shared.currentTime = 0
            }
        }
        do {
            try viewContext.save()
            WatchConnectivityManager.shared.invalidateContinueListeningCache()
            WatchConnectivityManager.shared.sendAuthoritativeLibraryList()
        } catch {
            logHome.error("Core Data save failed: \(error)")
        }
        scheduleLoadAll(debounce: 0.12)
    }

    func markNewEpisodeAsPlayed(_ episode: Episode) {
        do {
            try podcastService.markAsPlayed(episode)
        } catch {
            #if DEBUG
            print("❌ Failed to mark episode as played: \(error.localizedDescription)")
            #endif
        }
        scheduleLoadAll(debounce: 0.12)
    }

    /// "Remove" on the suggested row only dismisses the suggestion; the episode is untouched.
    func clearNextSuggestion() {
        suggestionStore.clear()
        scheduleLoadAll(debounce: 0.05)
    }

    func removeOnDeckEpisode(_ episode: Episode) {
        // Archive the episode from On Deck without marking it as played.
        // The episode retains its playback position and unplayed status;
        // `isArchivedFromOnDeck = true` excludes it from On Deck resolution.
        // Marking as unplayed (via the "Mark Unplayed" swipe action) clears
        // the archive flag, restoring the episode to On Deck.
        do {
            try podcastService.archiveFromOnDeck(episode)
            // The Watch's Continue Listening hides removed episodes too; refresh it.
            WatchConnectivityManager.shared.invalidateContinueListeningCache()
            WatchConnectivityManager.shared.sendAuthoritativeLibraryList()
        } catch {
            logHome.error("Failed to remove On Deck episode: \(error.localizedDescription, privacy: .public)")
        }

        scheduleLoadAll(debounce: 0.12)
    }

    // MARK: - Private

    private func observePlaybackHistoryChanges() {
        NotificationCenter.default.publisher(for: .playbackHistoryDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                // Debounce to allow the played-date/current-time save to settle first.
                self?.scheduleLoadAll(debounce: 0.2)
                // Push updated authoritative library list to Watch so it can prune stale files.
                WatchConnectivityManager.shared.sendAuthoritativeLibraryList()
            }
            .store(in: &cancellables)
    }

    private func observeSuggestionChanges() {
        NotificationCenter.default.publisher(for: .nextInPlaylistSuggestionDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleLoadAll(debounce: 0.1) }
            .store(in: &cancellables)
    }

    /// Entity names that affect the home feed.  Only reload when a save
    /// touches at least one of these — ignore SegmentSyncState, Download,
    /// Bookmark, WatchSyncState, etc.
    private static let homeRelevantEntities: Set<String> = [
        "Audiobook", "Episode", "Podcast", "ExternalBookLink"
    ]

    /// Attribute changes that only reflect playback position and never affect the
    /// Home feed layout.  When every updated object's changed keys are a subset
    /// of these, we skip the full reload.
    private static let positionOnlyKeys: Set<String> = [
        "currentTime", "lastPlaybackPosition"
    ]

    private func observeLibraryChanges() {
        NotificationCenter.default.publisher(for: Notification.Name.NSManagedObjectContextDidSave)
            .receive(on: RunLoop.main)
            .filter { [weak self] notification in
                guard let self,
                      let context = notification.object as? NSManagedObjectContext,
                      context.persistentStoreCoordinator === self.viewContext.persistentStoreCoordinator else {
                    return false
                }
                let inserted = notification.userInfo?[NSInsertedObjectsKey] as? Set<NSManagedObject> ?? []
                let updated  = notification.userInfo?[NSUpdatedObjectsKey]  as? Set<NSManagedObject> ?? []
                let deleted  = notification.userInfo?[NSDeletedObjectsKey]  as? Set<NSManagedObject> ?? []
                let allChanged = inserted.union(updated).union(deleted)
                // Must contain at least one home-relevant entity
                guard allChanged.contains(where: { Self.homeRelevantEntities.contains($0.entity.name ?? "") }) else {
                    return false
                }
                // If the save is entirely position-only updates (no inserts, no deletes,
                // no non-position attribute changes), skip the reload.
                if inserted.isEmpty && deleted.isEmpty && !updated.isEmpty {
                    let allPositionOnly = updated.allSatisfy { object in
                        guard Self.homeRelevantEntities.contains(object.entity.name ?? "") else {
                            return true // non-relevant entities don't matter
                        }
                        let keys = Set(object.changedValuesForCurrentEvent().keys)
                        return !keys.isEmpty && keys.isSubset(of: Self.positionOnlyKeys)
                    }
                    if allPositionOnly { return false }
                }
                return true
            }
            .sink { [weak self] _ in
                self?.scheduleLoadAll(debounce: 0.15)
            }
            .store(in: &cancellables)
    }

    private func apply(snapshot: HomeSnapshot) {
        if listeningRows != snapshot.listeningRows { listeningRows = snapshot.listeningRows }
        if onDeckRows != snapshot.onDeckRows { onDeckRows = snapshot.onDeckRows }
        if audiobookCount != snapshot.audiobookCount {
            audiobookCount = snapshot.audiobookCount
        }
        if podcastCount != snapshot.podcastCount {
            podcastCount = snapshot.podcastCount
        }
        if onDeckPodcastCount != snapshot.onDeckPodcastCount {
            onDeckPodcastCount = snapshot.onDeckPodcastCount
        }
        isLoaded = true
    }

    /// Resolves and validates the stored "Next in <playlist>" suggestion. An invalid one (playlist or
    /// item gone, item finished, item no longer in a manual playlist) is dropped from the store.
    nonisolated static func resolveNextSuggestion(
        in context: NSManagedObjectContext,
        store: NextInPlaylistSuggestionStore
    ) -> HomeListeningSnapshot? {
        guard let suggestion = store.load() else { return nil }

        let playlistRequest: NSFetchRequest<Playlist> = Playlist.fetchRequest()
        playlistRequest.predicate = NSPredicate(format: "id == %@", suggestion.playlistID as CVarArg)
        playlistRequest.fetchLimit = 1
        guard let playlist = try? context.fetch(playlistRequest).first else {
            store.clear()
            return nil
        }

        let object: NSManagedObject?
        switch suggestion.kind {
        case .episode:
            let request: NSFetchRequest<Episode> = Episode.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@ AND isPlayed == NO", suggestion.itemID as CVarArg)
            request.fetchLimit = 1
            object = try? context.fetch(request).first
        case .audiobook:
            let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@ AND isCompleted == NO", suggestion.itemID as CVarArg)
            request.fetchLimit = 1
            object = try? context.fetch(request).first
        }
        guard let object else {
            store.clear()
            return nil
        }

        if !playlist.isSmartPlaylist {
            let episode = object as? Episode
            let isMember = playlist.orderedItems.contains { item in
                if let itemEpisode = item.episode { return itemEpisode.objectID == object.objectID }
                if let podcast = item.podcast, let episode { return podcast.objectID == episode.podcast?.objectID }
                return false
            }
            guard isMember else {
                store.clear()
                return nil
            }
        }

        guard var row = HomeListeningSnapshot.capture(object) else { return nil }
        row.nextInPlaylistName = playlist.displayTitle
        return row
    }

    nonisolated static func buildSnapshot(
        in context: NSManagedObjectContext,
        suggestionStore: NextInPlaylistSuggestionStore = .shared
    ) throws -> HomeSnapshot {
        let now = Date()
        let continueListeningObjectIDs = try HomeFeedPolicy.continueListeningObjectIDs(
            in: context,
            referenceDate: now
        )

        // On Deck is now the seeded `onDeck` system smart playlist, resolved via
        // `SmartPlaylistResolver` (plan §5 — Home surface repoint). Manual
        // pinning and the OnDeckItem join are gone; items are always automatic
        // (`sortOrder == -1`), sourced directly from the resolved episodes.
        let onDeckPlaylistRequest: NSFetchRequest<Playlist> = Playlist.fetchRequest()
        onDeckPlaylistRequest.predicate = NSPredicate(
            format: "systemKey == %@",
            SmartPlaylistSystemKey.onDeck.rawValue
        )
        onDeckPlaylistRequest.fetchLimit = 1

        let onDeckPlaylist = try context.fetch(onDeckPlaylistRequest).first
        let onDeckDefinition = onDeckPlaylist?.smartDefinition
        let visibleOnDeckEpisodes: [Episode]
        if let onDeckDefinition {
            // `excludeArchivedFromOnDeck` mirrors the filter that
            // `SmartPlaylistSystemKey.resolveEpisodes` applies for every other queue
            // consumer. Home resolves the definition directly (for the played grace
            // window), so without this the "Remove" swipe would archive the episode
            // and then immediately re-fetch it straight back into the list.
            visibleOnDeckEpisodes = try SmartPlaylistResolver.resolve(
                onDeckDefinition,
                in: context,
                maxLimit: 50,
                playedGrace: SmartPlaylistResolver.displayedPlayedGrace,
                excludeArchivedFromOnDeck: true, caller: .home
            )
        } else {
            visibleOnDeckEpisodes = []
        }

        let audiobookCountRequest: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        let podcastCountRequest: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        let subscribedPodcastCount = try context.count(for: podcastCountRequest)

        // `onDeckPodcastCount` reflects how many subscribed shows currently feed
        // On Deck, per the seeded playlist's `.podcast` scope: the count of
        // `selectedPodcastIDs`, all subscribed shows for `.allShows`, or the
        // favorite subset for `.favoriteShows`. Drives the empty-state copy
        // ("You're all caught up" vs "Turn On Deck back on…") in HomeContentView.
        let onDeckPodcastCount: Int
        if let onDeckDefinition,
           let podcastRule = onDeckDefinition.rules.first(where: { $0.field == .podcast }),
           case .showScope(let scope) = podcastRule.value {
            switch scope.kind {
            case .selectedPodcastIDs:
                onDeckPodcastCount = scope.podcastIDs.count
            case .allShows:
                onDeckPodcastCount = subscribedPodcastCount
            case .favoriteShows:
                let favoriteRequest: NSFetchRequest<Podcast> = Podcast.fetchRequest()
                favoriteRequest.predicate = NSPredicate(format: "isFavorite == YES")
                onDeckPodcastCount = (try? context.count(for: favoriteRequest)) ?? 0
            }
        } else {
            onDeckPodcastCount = 0
        }

        let listeningRows = try continueListeningObjectIDs.compactMap { id in
            HomeListeningSnapshot.capture(try context.existingObject(with: id))
        }
        var onDeckRows = visibleOnDeckEpisodes.compactMap { HomeListeningSnapshot.capture($0) }
        if let suggested = resolveNextSuggestion(in: context, store: suggestionStore),
           !listeningRows.contains(where: { $0.id == suggested.id }) {
            onDeckRows.removeAll { $0.id == suggested.id }
            onDeckRows.insert(suggested, at: 0)
        }

        return HomeSnapshot(
            listeningRows: listeningRows,
            onDeckRows: onDeckRows,
            audiobookCount: try context.count(for: audiobookCountRequest),
            podcastCount: subscribedPodcastCount,
            onDeckPodcastCount: onDeckPodcastCount
        )
    }
}

// MARK: - EpisodeActionProvider Conformance

extension HomeViewModel: EpisodeActionProvider {
    func markPlayed(_ episode: Episode) {
        do {
            try podcastService.markAsPlayed(episode)
        } catch {
            #if DEBUG
            print("❌ Failed to mark episode as played: \(error.localizedDescription)")
            #endif
        }
        scheduleLoadAll(debounce: 0.12)
    }

    func markUnplayed(_ episode: Episode) {
        do {
            try podcastService.markAsUnplayed(episode)
        } catch {
            #if DEBUG
            print("❌ Failed to mark episode as unplayed: \(error.localizedDescription)")
            #endif
        }
        scheduleLoadAll(debounce: 0.12)
    }

    func addToOnDeck(_ episode: Episode) {
        // On Deck membership is now driven by the `onDeck` system smart playlist.
        // Retained as a protocol conformance stub; the legacy `OnDeckService`
        // addEpisode path is gone.
    }
}

struct HomeSnapshot {
    let listeningRows: [HomeListeningSnapshot]
    let onDeckRows: [HomeListeningSnapshot]
    let audiobookCount: Int
    let podcastCount: Int
    let onDeckPodcastCount: Int
}

/// Relationship-backed carousel metadata, captured by the owning view model outside rendering.
struct ContinueListeningArtworkSnapshot: Equatable, Sendable {
    var data: Data? = nil
    var url: String? = nil
    /// The episode's own artwork when it differs from the show's; see `EpisodeArtworkSelection`.
    var episodeURL: String? = nil
    var isFavorite = false
    var isFromStoryteller = false
    var cacheKey: String? = nil

    static func capture(_ object: NSManagedObject) -> Self {
        var snapshot = Self()
        if let episode = object as? Episode {
            let artwork = EpisodeArtworkSelection.resolve(for: episode)
            snapshot.data = artwork.showData
            snapshot.url = artwork.showURL
            snapshot.episodeURL = artwork.episodeURL
            snapshot.isFavorite = episode.podcast?.isFavorite == true
        } else if let book = object as? Audiobook {
            snapshot.data = book.artwork
            snapshot.isFromStoryteller = book.isFromStoryteller
        }
        if let playable = object as? any Playable {
            // A changed image must not reuse the previous decoded image/accent cache entry.
            snapshot.cacheKey = "continue-listening-\(playable.playableId)-\(snapshot.data?.hashValue ?? 0)"
        }
        return snapshot
    }
}

/// Home renders background-captured values; action handlers resolve the retained object ID.
struct HomeListeningSnapshot: Identifiable, Equatable {
    let id: UUID
    let objectID: NSManagedObjectID
    let title: String
    let author: String
    let isAudiobook: Bool
    var duration: TimeInterval
    var currentTime: TimeInterval
    let isPlayed: Bool
    let artwork: ContinueListeningArtworkSnapshot
    /// Set on the pinned On Deck row that continues a playlist ("Commute").
    var nextInPlaylistName: String? = nil
    /// Saved download state of an episode row (`.none` for audiobooks).
    var download: EpisodeDownloadPersistedState = .none

    /// Small accent caption above the title, e.g. "Next in Commute".
    var nextInPlaylistLabel: String? {
        nextInPlaylistName.map { "Next in \($0)" }
    }

    var progress: Double {
        guard duration.isFinite, duration > 0, currentTime.isFinite else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    var timeLabel: String {
        Self.timeLabel(duration: duration, currentTime: currentTime)
    }

    /// "Show · 34m left" on one line; just the time when there is no show name.
    var metadataLabel: String { Self.metadataLabel(author: author, timeLabel: timeLabel) }

    static func metadataLabel(author: String, timeLabel: String) -> String {
        author.isEmpty ? timeLabel : "\(author) · \(timeLabel)"
    }

    static func timeLabel(duration: TimeInterval, currentTime: TimeInterval) -> String {
        guard duration.isFinite, duration > 0, duration < Double(Int.max / 2), currentTime.isFinite else { return "Duration unavailable" }
        let remaining = max(0, duration - max(0, currentTime))
        let hours = Int(remaining) / 3600
        let minutes = Int(remaining) / 60 % 60
        return hours > 0 ? "\(hours)h \(minutes)m left" : "\(minutes)m left"
    }

    static func capture(_ object: NSManagedObject) -> Self? {
        guard let playable = object as? any Playable else { return nil }
        var row = Self(id: playable.playableId, objectID: object.objectID, title: playable.playableTitle,
                       author: playable.playableAuthor ?? "", isAudiobook: playable.playableType == .audiobook,
                       duration: playable.playableDuration, currentTime: playable.playableCurrentTime,
                       isPlayed: (playable as? Episode)?.isPlayed ?? (playable as? Audiobook)?.isCompleted ?? false,
                       artwork: .capture(object))
        if let episode = object as? Episode { row.download = .capture(episode) }
        return row
    }
}
