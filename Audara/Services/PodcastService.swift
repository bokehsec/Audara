//
//  PodcastService.swift
//  Audara
//
//  Created on 2025-12-29.
//  TASK-202: PodcastService Implementation
//
//  Core service for managing podcast subscriptions and episodes
//

import Foundation
import CoreData
import Combine
import FeedKit
import os

struct PodcastListSnapshot {
    var newEpisodeCounts: [UUID: Int] = [:]
    var lastPlayedDates: [NSManagedObjectID: Date] = [:]

    static func build(podcastIDs: [NSManagedObjectID], in context: NSManagedObjectContext) throws -> Self {
        var snapshot = Self()
        for objectID in podcastIDs {
            guard let podcast = try context.existingObject(with: objectID) as? Podcast,
                  let id = podcast.id, !podcast.isDeleted else { continue }
            let count = NSFetchRequest<Episode>(entityName: "Episode")
            count.predicate = NSPredicate(format: "podcast == %@ AND isNew == YES AND isPlayed == NO", podcast)
            snapshot.newEpisodeCounts[id] = try context.count(for: count)
            let latest = NSFetchRequest<NSDictionary>(entityName: "Episode")
            latest.resultType = .dictionaryResultType
            latest.propertiesToFetch = ["playedDate"]
            latest.predicate = NSPredicate(format: "podcast == %@ AND playedDate != nil", podcast)
            latest.sortDescriptors = [NSSortDescriptor(key: "playedDate", ascending: false)]
            latest.fetchLimit = 1
            snapshot.lastPlayedDates[objectID] = (try context.fetch(latest).first?["playedDate"] as? Date) ?? .distantPast
        }
        return snapshot
    }
}

/// Service for managing podcast subscriptions, feed parsing, and episode management
@MainActor
class PodcastService: ObservableObject {

    // MARK: - Published Properties

    @Published var podcasts: [Podcast] = []
    @Published var isRefreshing = false
    @Published var lastError: Error?

    // MARK: - Dependencies

    private let persistenceController: PersistenceController
    private let context: NSManagedObjectContext

    // MARK: - Private Properties

    private var cancellables = Set<AnyCancellable>()
    private var hasScheduledArtworkBackfill = false
    private static let refreshLog = Logger(subsystem: "com.audara.app", category: "refresh")

    private static let lastSuccessfulFullRefreshKey = "com.audara.lastSuccessfulPodcastRefreshAt"

    var lastSuccessfulFullRefresh: Date? {
        UserDefaults.standard.object(forKey: Self.lastSuccessfulFullRefreshKey) as? Date
    }

    private static func normalizedSearchString(_ value: String?) -> String {
        (value ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private static func titleMatchRank(for title: String?, query: String) -> Int {
        let normalizedTitle = normalizedSearchString(title)
        let normalizedQuery = normalizedSearchString(query)

        guard !normalizedTitle.isEmpty, !normalizedQuery.isEmpty else {
            return 3
        }
        if normalizedTitle == normalizedQuery {
            return 0
        }
        if normalizedTitle.hasPrefix(normalizedQuery) {
            return 1
        }
        if normalizedTitle.contains(normalizedQuery) {
            return 2
        }
        return 3
    }

    // MARK: - Initialization

    init(persistenceController: PersistenceController = .shared) {
        self.persistenceController = persistenceController
        self.context = persistenceController.container.viewContext

        loadPodcasts()
    }

    // MARK: - Public Methods

    func listSnapshot(podcastIDs: [NSManagedObjectID]) async throws -> PodcastListSnapshot {
        try await persistenceController.performBackgroundTask(name: "podcast-list-summary") { context in
            let interval = PerformanceLogger.shared.beginInterval("PodcastViewModel.computeNewEpisodeCounts")
            var outcome = PerformanceOutcome.failure
            defer { PerformanceLogger.shared.endInterval(interval, outcome: outcome, items: podcastIDs.count, budgetMs: 100) }
            let snapshot = try PodcastListSnapshot.build(podcastIDs: podcastIDs, in: context)
            outcome = .success
            return snapshot
        }
    }

    /// Load all subscribed podcasts from Core Data
    func loadPodcasts() {
        let interval = PerformanceLogger.shared.beginInterval("PodcastService.loadPodcasts")
        var resultCount = 0
        defer {
            PerformanceLogger.shared.endInterval(interval, result: "count=\(resultCount)")
        }

        let fetchRequest: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        fetchRequest.sortDescriptors = [
            NSSortDescriptor(keyPath: \Podcast.title, ascending: true)
        ]

        do {
            let fetchedPodcasts = try context.fetch(fetchRequest)
            resultCount = fetchedPodcasts.count
            podcasts = fetchedPodcasts
            #if DEBUG
            print("📚 Loaded \(podcasts.count) podcasts")
            #endif
        } catch {
            #if DEBUG
            print("❌ Failed to load podcasts: \(error.localizedDescription)")
            #endif
            lastError = error
        }
    }

    func searchSubscribedEpisodes(
        matchingTitle query: String,
        maxPerPodcast: Int = 10,
        maxTotal: Int = 60
    ) throws -> [Episode] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let interval = PerformanceLogger.shared.beginInterval(
            "PodcastService.searchSubscribedEpisodes",
            metadata: "queryLength=\(trimmedQuery.count), maxPerPodcast=\(maxPerPodcast), maxTotal=\(maxTotal)"
        )
        var fetchedCount = 0
        var resultCount = 0
        defer {
            PerformanceLogger.shared.endInterval(
                interval,
                result: "fetched=\(fetchedCount), results=\(resultCount)"
            )
        }

        guard !trimmedQuery.isEmpty, maxPerPodcast > 0, maxTotal > 0 else {
            return []
        }

        let fetchRequest: NSFetchRequest<Episode> = Episode.fetchRequest()
        fetchRequest.predicate = NSPredicate(
            format: "podcast != nil AND podcast.subscribed != nil AND title CONTAINS[cd] %@",
            trimmedQuery
        )
        fetchRequest.sortDescriptors = [
            NSSortDescriptor(keyPath: \Episode.pubDate, ascending: false),
            NSSortDescriptor(keyPath: \Episode.title, ascending: true)
        ]
        fetchRequest.relationshipKeyPathsForPrefetching = ["podcast"]
        fetchRequest.fetchBatchSize = max(maxTotal * 2, 100)

        let episodes = try context.fetch(fetchRequest)
        fetchedCount = episodes.count
        let rankedEpisodes = episodes.sorted { lhs, rhs in
            let lhsRank = Self.titleMatchRank(for: lhs.title, query: trimmedQuery)
            let rhsRank = Self.titleMatchRank(for: rhs.title, query: trimmedQuery)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }

            let lhsDate = lhs.pubDate ?? .distantPast
            let rhsDate = rhs.pubDate ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }

            let lhsTitle = lhs.title ?? ""
            let rhsTitle = rhs.title ?? ""
            if lhsTitle != rhsTitle {
                return lhsTitle.localizedCaseInsensitiveCompare(rhsTitle) == .orderedAscending
            }

            let lhsPodcastTitle = lhs.podcast?.title ?? ""
            let rhsPodcastTitle = rhs.podcast?.title ?? ""
            return lhsPodcastTitle.localizedCaseInsensitiveCompare(rhsPodcastTitle) == .orderedAscending
        }

        var countsByPodcastID: [NSManagedObjectID: Int] = [:]
        var results: [Episode] = []
        results.reserveCapacity(min(rankedEpisodes.count, maxTotal))

        for episode in rankedEpisodes {
            guard let podcast = episode.podcast else { continue }
            let currentCount = countsByPodcastID[podcast.objectID, default: 0]
            guard currentCount < maxPerPodcast else { continue }

            countsByPodcastID[podcast.objectID] = currentCount + 1
            results.append(episode)

            if results.count >= maxTotal {
                break
            }
        }

        resultCount = results.count
        return results
    }

    func searchPlaylistContent(
        matching query: String,
        maxEpisodes: Int = 100
    ) throws -> PlaylistContentSearchResults {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let interval = PerformanceLogger.shared.beginInterval(
            "PodcastService.searchPlaylistContent",
            metadata: "queryLength=\(trimmedQuery.count), maxEpisodes=\(maxEpisodes)"
        )
        var podcastCount = 0
        var episodeCount = 0
        defer {
            PerformanceLogger.shared.endInterval(
                interval,
                result: "podcasts=\(podcastCount), episodes=\(episodeCount)"
            )
        }

        guard !trimmedQuery.isEmpty, maxEpisodes > 0 else {
            return .empty
        }

        let podcastRequest: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        podcastRequest.predicate = NSPredicate(
            format: "subscribed != nil AND (title CONTAINS[cd] %@ OR author CONTAINS[cd] %@)",
            trimmedQuery,
            trimmedQuery
        )
        podcastRequest.sortDescriptors = [
            NSSortDescriptor(keyPath: \Podcast.title, ascending: true)
        ]
        let matchedPodcasts = try context.fetch(podcastRequest)
        podcastCount = matchedPodcasts.count

        let episodeRequest: NSFetchRequest<Episode> = Episode.fetchRequest()
        episodeRequest.predicate = NSPredicate(
            format: "podcast != nil AND podcast.subscribed != nil AND (title CONTAINS[cd] %@ OR podcast.title CONTAINS[cd] %@)",
            trimmedQuery,
            trimmedQuery
        )
        episodeRequest.sortDescriptors = [
            NSSortDescriptor(keyPath: \Episode.pubDate, ascending: false),
            NSSortDescriptor(keyPath: \Episode.title, ascending: true)
        ]
        episodeRequest.relationshipKeyPathsForPrefetching = ["podcast"]
        episodeRequest.fetchLimit = maxEpisodes * 2
        episodeRequest.fetchBatchSize = max(maxEpisodes, 100)

        let matchedEpisodes = try context.fetch(episodeRequest)
            .sorted { lhs, rhs in
                let lhsPodcastTitle = lhs.podcast?.title ?? ""
                let rhsPodcastTitle = rhs.podcast?.title ?? ""
                if lhsPodcastTitle != rhsPodcastTitle {
                    return lhsPodcastTitle.localizedCaseInsensitiveCompare(rhsPodcastTitle) == .orderedAscending
                }

                let lhsDate = lhs.pubDate ?? .distantPast
                let rhsDate = rhs.pubDate ?? .distantPast
                if lhsDate != rhsDate {
                    return lhsDate > rhsDate
                }

                return (lhs.title ?? "").localizedCaseInsensitiveCompare(rhs.title ?? "") == .orderedAscending
            }

        episodeCount = min(matchedEpisodes.count, maxEpisodes)
        return PlaylistContentSearchResults(
            podcasts: matchedPodcasts,
            episodes: Array(matchedEpisodes.prefix(maxEpisodes))
        )
    }

    /// Defers artwork backfill so launch responsiveness is not impacted by startup I/O.
    func scheduleArtworkBackfillIfNeeded() {
        guard !hasScheduledArtworkBackfill else { return }
        hasScheduledArtworkBackfill = true
        Task(priority: .background) { [weak self] in
            await self?.backfillMissingArtwork()
        }
    }

    /// Download artwork for podcasts that have an artworkURL but no artworkData,
    /// and re-fetch feeds for podcasts missing artworkURL entirely
    func backfillMissingArtwork() async {
        let missingURLIDs = podcasts
            .filter {
                Self.normalizedArtworkURLString($0.artworkURL) == nil &&
                ($0.feedURL?.isEmpty == false)
            }
            .map(\.objectID)
        let missingDataIDs = podcasts
            .filter {
                Self.normalizedArtworkURLString($0.artworkURL) != nil &&
                $0.artworkData == nil
            }
            .map(\.objectID)

        guard !missingURLIDs.isEmpty || !missingDataIDs.isEmpty else { return }

        if !missingURLIDs.isEmpty {
            #if DEBUG
            print("🖼️ Re-fetching \(missingURLIDs.count) feed(s) to find artwork URLs")
            #endif
            for podcastID in missingURLIDs {
                if Task.isCancelled { break }
                let backgroundContext = persistenceController.makeBackgroundContext(name: "artwork-backfill-feed")
                let feedFetcher = PodcastFeedFetcher(context: backgroundContext)
                do {
                    _ = try await feedFetcher.fetchAndParse(podcastObjectID: podcastID)
                } catch {
                    #if DEBUG
                    print("⚠️ Feed re-fetch failed for \(podcastID): \(error.localizedDescription)")
                    #endif
                }
            }
        }

        if !missingDataIDs.isEmpty {
            #if DEBUG
            print("🖼️ Downloading artwork for \(missingDataIDs.count) podcast(s)")
            #endif
            let persistenceController = self.persistenceController
            let maxConcurrent = 4
            let idArray = Array(missingDataIDs)
            for batchStart in stride(from: 0, to: idArray.count, by: maxConcurrent) {
                if Task.isCancelled { break }
                let batch = Array(idArray[batchStart..<min(batchStart + maxConcurrent, idArray.count)])
                await withTaskGroup(of: Void.self) { group in
                    for podcastID in batch {
                        group.addTask {
                            if Task.isCancelled { return }
                            let backgroundContext = persistenceController.makeBackgroundContext(name: "artwork-backfill-download")
                            let feedFetcher = PodcastFeedFetcher(context: backgroundContext)
                            await feedFetcher.downloadArtwork(for: podcastID)
                        }
                    }
                }
            }
        }

        await MainActor.run {
            self.loadPodcasts()
            #if DEBUG
            print("✅ Artwork backfill complete")
            #endif
        }
    }

    /// Subscribe to a new podcast by feed URL
    /// - Parameter feedURL: The RSS/Atom feed URL
    /// - Returns: The newly created Podcast entity
    /// - Throws: PodcastServiceError if subscription fails
    func subscribe(to feedURL: String) async throws -> Podcast {
        let normalizedFeedURL = Self.normalizeURL(feedURL)
        #if DEBUG
        print("📡 Subscribing to: \(normalizedFeedURL)")
        #endif
        let subscribeStart = Date()

        // Check if already subscribed
        if let _ = try findPodcast(byFeedURL: normalizedFeedURL) {
            #if DEBUG
            print("⚠️ Already subscribed to this podcast")
            #endif
            throw PodcastServiceError.alreadySubscribed
        }

        // Fetch and parse feed FIRST to get metadata (especially title)
        // This prevents Core Data validation error on required 'title' field
        let feedFetcher = PodcastFeedFetcher(context: context)

        // Create temporary podcast entity to fetch metadata
        // This entity is NOT saved yet, so validation won't be triggered
        let tempPodcast = Podcast(context: context)
        tempPodcast.id = UUID()
        tempPodcast.feedURL = normalizedFeedURL
        tempPodcast.subscribed = Date()
        tempPodcast.refreshInterval = 21600 // 6 hours default
        tempPodcast.autoDownload = UserDefaults.standard.bool(forKey: "autoDownloadNewEpisodes")
        tempPodcast.notificationsEnabled = true
        tempPodcast.retentionPolicy = "all"

        // Fetch feed and populate metadata (including required 'title')
        do {
            let result = try await feedFetcher.fetchAndParse(podcast: tempPodcast)
            #if DEBUG
            print("✅ Subscribed and fetched \(result.new) episodes")
            #endif
        } catch {
            #if DEBUG
            print("⚠️ Feed fetch failed, discarding podcast: \(error.localizedDescription)")
            #endif
            // Don't need to delete from context - it was never saved
            context.rollback()
            throw error
        }

        // Now save with all required fields populated
        try context.save()

        // Auto-download newly discovered episodes (if enabled)
        PodcastDownloadManager.shared.autoDownloadNewEpisodes(
            for: tempPodcast,
            since: subscribeStart,
            trigger: .subscribe
        )

        // Reload podcasts list
        loadPodcasts()

        return tempPodcast
    }

    /// Unsubscribe from a podcast
    /// - Parameter podcast: The podcast to unsubscribe from
    func unsubscribe(from podcast: Podcast) throws {
        #if DEBUG
        print("🗑️ Unsubscribing from: \(podcast.title ?? "Unknown")")
        #endif

        // Refresh object to ensure valid state
        context.refresh(podcast, mergeChanges: false)
        var affectedPlaylists = Set<Playlist>()
        if let showItems = podcast.playlistItems as? Set<PlaylistItem> {
            affectedPlaylists.formUnion(showItems.compactMap(\.playlist))
        }

        // Delete episodes explicitly first to avoid cascade validation conflicts
        if let episodes = podcast.episodes?.allObjects as? [Episode] {
            let downloadManager = PodcastDownloadManager.shared

            for episode in episodes {
                if let episodeItems = episode.playlistItems as? Set<PlaylistItem> {
                    affectedPlaylists.formUnion(episodeItems.compactMap(\.playlist))
                }

                // Cancel active downloads
                if let episodeId = episode.id, downloadManager.activeDownloads[episodeId] != nil {
                    downloadManager.cancelDownload(for: episode)
                }

                // Delete downloaded files
                if episode.localFileURL != nil {
                    try? downloadManager.deleteDownload(for: episode)
                }

                // Delete Core Data objects (Download entity will cascade from Episode)
                context.delete(episode)
            }
        }

        // Now delete the podcast
        context.delete(podcast)
        let cleanupDate = Date()
        for playlist in affectedPlaylists where !playlist.isDeleted {
            playlist.updatedAt = cleanupDate
        }

        try context.save()

        // Reload podcasts list
        loadPodcasts()

        #if DEBUG
        print("✅ Unsubscribed successfully")
        #endif
    }

    /// Import podcasts from OPML file
    /// - Parameter opmlData: The OPML file data
    /// - Returns: Import result with counts of successful and failed imports
    /// - Throws: OPMLParserError if OPML parsing fails
    func importFromOPML(_ opmlData: Data) async throws -> OPMLImportResult {
        #if DEBUG
        print("📥 Importing podcasts from OPML...")
        #endif

        // Parse OPML file
        let parser = OPMLParser()
        let feeds = try parser.parse(opmlData)

        #if DEBUG
        print("📋 Found \(feeds.count) feeds in OPML file")
        #endif
        return try await importFeeds(feeds)
    }

    /// Import podcasts from parsed OPML feeds
    /// - Parameter feeds: Parsed OPML feeds
    /// - Returns: Import result with counts of successful and failed imports
    func importFeeds(_ feeds: [OPMLFeed]) async throws -> OPMLImportResult {
        var successCount = 0
        var skippedCount = 0
        var failedCount = 0
        var errors: [String] = []

        // Subscribe to each feed
        for feed in feeds {
            do {
                let normalizedFeedURL = Self.normalizeURL(feed.xmlUrl)

                // Check if already subscribed
                if let _ = try findPodcast(byFeedURL: normalizedFeedURL) {
                    #if DEBUG
                    print("⏭️ Skipping already subscribed: \(feed.title ?? feed.xmlUrl)")
                    #endif
                    skippedCount += 1
                    continue
                }

                // Create new podcast subscription
                let podcast = Podcast(context: context)
                podcast.id = UUID()
                podcast.feedURL = normalizedFeedURL
                podcast.title = feed.title
                podcast.desc = feed.description
                podcast.subscribed = Date()
                podcast.refreshInterval = 21600 // 6 hours default
                podcast.autoDownload = UserDefaults.standard.bool(forKey: "autoDownloadNewEpisodes")
                podcast.notificationsEnabled = true
                podcast.retentionPolicy = "all"

                successCount += 1
                #if DEBUG
                print("✅ Imported: \(feed.title ?? feed.xmlUrl)")
                #endif
            } catch {
                failedCount += 1
                let errorMsg = "\(feed.title ?? feed.xmlUrl): \(error.localizedDescription)"
                errors.append(errorMsg)
                #if DEBUG
                print("❌ Failed to import: \(errorMsg)")
                #endif
            }
        }

        // Save all at once
        if successCount > 0 {
            try context.save()
        }

        // Fetch feeds in parallel for all imported podcasts
        if successCount > 0 {
            #if DEBUG
            print("📡 Fetching feeds for \(successCount) imported podcasts...")
            #endif
            await fetchFeedsForImportedPodcasts(feeds)
        }

        // Reload podcasts list
        loadPodcasts()

        let result = OPMLImportResult(
            totalFeeds: feeds.count,
            imported: successCount,
            skipped: skippedCount,
            failed: failedCount,
            errors: errors
        )

        #if DEBUG
        print("📊 OPML import complete: \(successCount) imported, \(skippedCount) skipped, \(failedCount) failed")
        #endif

        return result
    }

    /// Get all episodes for a specific podcast
    /// - Parameter podcast: The podcast to get episodes for
    /// - Returns: Array of episodes, sorted by show type and metadata (fallback newest first)
    func getEpisodes(for podcast: Podcast) -> [Episode] {
        PodcastEpisodeOrdering.orderedEpisodes(for: podcast)
    }

    /// Total episode count for a podcast (cheap DB count, no faulting).
    func totalEpisodeCount(for podcast: Podcast) -> Int {
        let request: NSFetchRequest<Episode> = Episode.fetchRequest()
        request.predicate = NSPredicate(format: "podcast == %@", podcast)
        return (try? context.count(for: request)) ?? 0
    }

    /// Paginated episode fetch using Core Data fetch limits.
    /// - Parameters:
    ///   - podcast: The podcast to fetch episodes for
    ///   - limit: Maximum number of episodes to return
    ///   - offset: Number of episodes to skip (for pagination)
    /// - Returns: Array of episodes sorted by show type
    func getEpisodes(for podcast: Podcast, limit: Int, offset: Int) -> [Episode] {
        let request: NSFetchRequest<Episode> = Episode.fetchRequest()
        request.predicate = NSPredicate(format: "podcast == %@", podcast)
        request.sortDescriptors = PodcastEpisodeOrdering.coreDataSortDescriptors(for: podcast)
        request.fetchLimit = limit
        request.fetchOffset = offset
        request.relationshipKeyPathsForPrefetching = ["podcast"]
        request.fetchBatchSize = limit

        let episodes = (try? context.fetch(request)) ?? []

        // Re-apply the full in-memory sort for tiebreaker consistency
        return PodcastEpisodeOrdering.orderedEpisodes(episodes, podcast: podcast)
    }

    /// Search episodes for a podcast by title/description across the podcast's
    /// entire catalog, not just the pages already loaded into the detail list.
    /// - Parameter limit: Maximum results to return; `nil` returns every match.
    func searchEpisodes(for podcast: Podcast, matching query: String, limit: Int? = nil) -> [Episode] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let request: NSFetchRequest<Episode> = Episode.fetchRequest()
        request.predicate = NSPredicate(
            format: "podcast == %@ AND (title CONTAINS[cd] %@ OR desc CONTAINS[cd] %@)",
            podcast, trimmed, trimmed
        )
        request.sortDescriptors = PodcastEpisodeOrdering.coreDataSortDescriptors(for: podcast)
        if let limit {
            request.fetchLimit = limit
        }
        request.fetchBatchSize = PodcastViewModel.pageSize
        request.relationshipKeyPathsForPrefetching = ["podcast"]

        let episodes = (try? context.fetch(request)) ?? []
        return PodcastEpisodeOrdering.orderedEpisodes(episodes, podcast: podcast)
    }

    /// Mark episode as played
    /// - Parameter episode: The episode to mark as played
    func markAsPlayed(_ episode: Episode) throws {
        episode.isPlayed = true
        episode.playedDate = Date()
        episode.isNew = false
        episode.currentTime = 0

        try context.save()

        PodcastDownloadManager.shared.handleEpisodesMarkedPlayed([episode])
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackCompleted)

        #if DEBUG
        print("✅ Marked episode as played: \(episode.title ?? "Unknown")")
        #endif
    }

    /// Mark episode as unplayed
    /// - Parameter episode: The episode to mark as unplayed
    func markAsUnplayed(_ episode: Episode) throws {
        episode.isPlayed = false
        episode.playedDate = nil
        episode.isArchivedFromOnDeck = false

        try context.save()

        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackState)

        #if DEBUG
        print("✅ Marked episode as unplayed: \(episode.title ?? "Unknown")")
        #endif
    }

    /// Archive an episode from the On Deck feed without marking it as played.
    /// The episode retains its playback position and unplayed status but is
    /// excluded from On Deck resolution via the `isArchivedFromOnDeck` flag.
    func archiveFromOnDeck(_ episode: Episode) throws {
        episode.isArchivedFromOnDeck = true

        try context.save()

        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackState)

        #if DEBUG
        print("✅ Archived episode from On Deck: \(episode.title ?? "Unknown")")
        #endif
    }

    /// Mark all episodes as played for a podcast
    func markAllAsPlayed(for podcast: Podcast) throws {
        guard let episodes = podcast.episodes?.allObjects as? [Episode] else { return }
        let unplayed = episodes.filter { !$0.isPlayed }
        guard !unplayed.isEmpty else { return }
        for episode in unplayed {
            episode.isPlayed = true
            episode.playedDate = Date()
            episode.isNew = false
            episode.currentTime = 0
        }
        try context.save()

        PodcastDownloadManager.shared.handleEpisodesMarkedPlayed(unplayed)
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackCompleted)
    }

    /// Toggle favorite status for episode
    /// - Parameter episode: The episode to toggle
    func toggleFavorite(_ episode: Episode) throws {
        episode.isFavorite.toggle()

        try context.save()
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodeFavorite)

        #if DEBUG
        print("✅ Toggled favorite: \(episode.title ?? "Unknown") -> \(episode.isFavorite)")
        #endif
    }

    /// Toggle favorite status for a podcast/show.
    func toggleFavoriteShow(_ podcast: Podcast) throws {
        podcast.isFavorite.toggle()
        try context.save()
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.podcastFavorite)

        #if DEBUG
        print("✅ Toggled favorite show: \(podcast.title ?? "Unknown") -> \(podcast.isFavorite)")
        #endif
    }

    /// Update per-podcast auto-download setting
    func setAutoDownload(_ enabled: Bool, for podcast: Podcast) throws {
        podcast.autoDownload = enabled
        try context.save()
    }

    /// Get new (unplayed) episode count for a podcast
    /// - Parameter podcast: The podcast to count new episodes for
    /// - Returns: Count of new episodes
    func newEpisodeCount(for podcast: Podcast) -> Int {
        guard let episodes = podcast.episodes?.allObjects as? [Episode] else {
            return 0
        }

        return episodes.filter { $0.isNew && !$0.isPlayed }.count
    }

    /// Refresh a single podcast's feed
    /// - Parameter podcast: The podcast to refresh
    /// - Returns: FeedResult with counts of new, updated, and skipped episodes
    /// - Throws: FeedFetchError if fetching or parsing fails
    func refreshPodcast(
        _ podcast: Podcast,
        autoDownload: Bool = false,
        trigger: AutoDownloadTrigger = .manual
    ) async throws -> FeedResult {
        #if DEBUG
        print("🔄 Refreshing podcast: \(podcast.title ?? "Unknown")")
        #endif
        isRefreshing = true
        RemoteTelemetry.refreshStarted()
        let timingStart = UITimings.now()
        var refreshOutcome = PerformanceOutcome.failure

        defer {
            isRefreshing = false
            UITimings.record(PerformanceOperationName.podcastRefresh, since: timingStart, outcome: refreshOutcome)
        }

        let queueStartedAt = Date()
        let refreshStart = Date()
        let podcastID = podcast.objectID
        let persistenceController = self.persistenceController

        let result = try await Task.detached(priority: .utility) {
            let backgroundContext = persistenceController.makeBackgroundContext(name: "refresh-single")
            let feedFetcher = PodcastFeedFetcher(context: backgroundContext)
            return try await feedFetcher.fetchAndParse(podcastObjectID: podcastID)
        }.value
        let queueWait = refreshStart.timeIntervalSince(queueStartedAt) * 1000
        Self.refreshLog.info("refresh.single.queue_wait_ms=\(String(format: "%.1f", queueWait), privacy: .public)")

        #if DEBUG
        print("✅ Refreshed \(podcast.title ?? "Unknown"): \(result.summary)")
        #endif

        // Reload podcasts list to reflect changes
        loadPodcasts()

        if autoDownload {
            PodcastDownloadManager.shared.autoDownloadNewEpisodes(
                for: podcast,
                since: refreshStart,
                trigger: trigger
            )
        }
        PodcastDownloadManager.shared.reconcileProtectedReadinessDownloads(reason: "refresh-single")
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.feedRefresh)

        refreshOutcome = .success
        return result
    }

    /// Refresh all subscribed podcasts
    func refreshAll(
        autoDownload: Bool = false,
        trigger: AutoDownloadTrigger = .manual
    ) async -> RefreshSummary {
        #if DEBUG
        print("🔄 Refreshing all podcasts...")
        #endif
        isRefreshing = true
        let timingStart = UITimings.now()
        let podcastCount = podcasts.count
        var refreshOutcome: PerformanceOutcome = .failure

        defer {
            isRefreshing = false
            RemoteTelemetry.refreshFinished()
            UITimings.record(PerformanceOperationName.podcastRefreshAll, since: timingStart, outcome: refreshOutcome, items: podcastCount)
        }

        let refreshQueueStartedAt = Date()
        let refreshStart = Date()
        let queueWait = refreshStart.timeIntervalSince(refreshQueueStartedAt) * 1000
        Self.refreshLog.info("refresh.full.queue_wait_ms=\(String(format: "%.1f", queueWait), privacy: .public)")

        let entries = podcasts.map {
            RefreshEntry(
                objectID: $0.objectID,
                title: $0.title ?? $0.feedURL ?? "Unknown"
            )
        }
        let persistenceController = self.persistenceController
        let maxConcurrent = 4
        var successCount = 0
        var failedCount = 0
        var totalNew = 0

        for batchStart in stride(from: 0, to: entries.count, by: maxConcurrent) {
            if Task.isCancelled { break }
            let batch = Array(entries[batchStart..<min(batchStart + maxConcurrent, entries.count)])

            await withTaskGroup(of: (String, FeedResult?, Error?).self) { group in
                for entry in batch {
                    group.addTask(priority: .utility) {
                        if Task.isCancelled {
                            return (entry.title, nil, CancellationError())
                        }
                        let backgroundContext = persistenceController.makeBackgroundContext(name: "refresh-all")
                        let feedFetcher = PodcastFeedFetcher(context: backgroundContext)
                        do {
                            let result = try await feedFetcher.fetchAndParse(podcastObjectID: entry.objectID)
                            return (entry.title, result, nil)
                        } catch {
                            return (entry.title, nil, error)
                        }
                    }
                }

                for await (title, result, error) in group {
                    if let result {
                        successCount += 1
                        totalNew += result.new
                        #if DEBUG
                        print("✅ \(title): \(result.summary)")
                        #endif
                    } else if let error {
                        failedCount += 1
                        if error is CancellationError {
                            #if DEBUG
                            print("⚠️ \(title): refresh cancelled")
                            #endif
                        } else {
                            // Named in release logs too: a feed that fails every refresh is
                            // otherwise invisible ("34 ok, 1 failed").
                            Self.refreshLog.error(
                                "refresh.feed_failed title=\(title, privacy: .public) error=\(String(describing: error), privacy: .public)"
                            )
                            #if DEBUG
                            print("❌ \(title): \(error.localizedDescription)")
                            #endif
                        }
                    }
                }
            }
        }

        let summary = RefreshSummary(successfulFeeds: successCount, failedFeeds: failedCount, totalNewEpisodes: totalNew)
        #if DEBUG
        print("📊 Refresh complete: \(summary.successfulFeeds) succeeded, \(summary.failedFeeds) failed, \(summary.totalNewEpisodes) new episodes")
        #endif

        // Reload podcasts list to reflect changes
        loadPodcasts()

        if summary.failedFeeds == 0 {
            UserDefaults.standard.set(Date(), forKey: Self.lastSuccessfulFullRefreshKey)
        }

        let durationMs = Date().timeIntervalSince(refreshStart) * 1000
        Self.refreshLog.info(
            "refresh.full.duration_ms=\(String(format: "%.1f", durationMs), privacy: .public) success=\(summary.successfulFeeds, privacy: .public) failed=\(summary.failedFeeds, privacy: .public)"
        )

        if autoDownload {
            let maxDownloads: Int? = trigger == .startup
                ? UserDefaults.standard.integer(forKey: "autoDownloadMaxPerSession")
                : nil
            PodcastDownloadManager.shared.autoDownloadNewEpisodes(
                since: refreshStart,
                trigger: trigger,
                maxDownloads: maxDownloads
            )
        }
        PodcastDownloadManager.shared.reconcileProtectedReadinessDownloads(reason: "refresh-all")
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.feedRefresh)
        refreshOutcome = Task.isCancelled ? .cancelled : (summary.failedFeeds == 0 ? .success : .failure)

        return summary
    }

    /// Get the next unplayed episode after the given episode (by pubDate order)
    /// - Parameter episode: The episode that just finished
    /// - Returns: The next unplayed episode from the same podcast, or nil
    func nextUnplayedEpisode(after episode: Episode) -> Episode? {
        guard let podcast = episode.podcast else {
            return nil
        }

        let ordered = PodcastEpisodeOrdering.playbackOrderedEpisodes(for: podcast)

        // Find current episode's position, then look for next unplayed
        guard let currentIndex = ordered.firstIndex(where: { $0.objectID == episode.objectID }) else {
            return nil
        }

        // Search forward from current position
        for index in (currentIndex + 1)..<ordered.count {
            if !ordered[index].isPlayed {
                return ordered[index]
            }
        }

        return nil
    }

    // MARK: - Private Methods

    static func normalizedArtworkURLString(_ rawValue: String?) -> String? {
        guard let trimmed = rawValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }

        let candidate = trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
        guard URL(string: candidate) != nil else {
            return nil
        }
        return candidate
    }

    /// Normalize a feed URL for consistent comparison and storage.
    /// Strips trailing slashes, lowercases scheme and host, removes common tracking parameters.
    static func normalizeURL(_ urlString: String) -> String {
        guard var components = URLComponents(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Lowercase scheme and host
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()

        // Strip trailing slashes from path
        while components.path.hasSuffix("/") && components.path != "/" {
            components.path = String(components.path.dropLast())
        }

        // Remove common tracking query parameters
        let trackingParams: Set<String> = ["utm_source", "utm_medium", "utm_campaign", "utm_content", "utm_term", "ref", "source"]
        if let queryItems = components.queryItems {
            let filtered = queryItems.filter { !trackingParams.contains($0.name.lowercased()) }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }

        return components.string ?? urlString
    }

    /// Find a podcast by feed URL
    private func findPodcast(byFeedURL feedURL: String) throws -> Podcast? {
        let normalized = Self.normalizeURL(feedURL)
        let fetchRequest: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "feedURL == %@", normalized)
        fetchRequest.fetchLimit = 1

        let results = try context.fetch(fetchRequest)
        return results.first
    }

    /// Fetch feeds in parallel for imported podcasts (batched, max 4 concurrent)
    private func fetchFeedsForImportedPodcasts(_ feeds: [OPMLFeed]) async {
        let maxConcurrent = 4
        var successCount = 0
        var failedCount = 0

        for batchStart in stride(from: 0, to: feeds.count, by: maxConcurrent) {
            if Task.isCancelled { break }
            let batch = Array(feeds[batchStart..<min(batchStart + maxConcurrent, feeds.count)])

            await withTaskGroup(of: (String, FeedResult?, Error?).self) { group in
                for feed in batch {
                    group.addTask { @MainActor in
                        guard let podcast = try? self.findPodcast(byFeedURL: feed.xmlUrl) else {
                            return (feed.xmlUrl, nil, FeedFetchError.invalidURL)
                        }
                        let feedFetcher = PodcastFeedFetcher(context: self.context)
                        do {
                            let result = try await feedFetcher.fetchAndParse(podcast: podcast)
                            return (feed.xmlUrl, result, nil)
                        } catch {
                            return (feed.xmlUrl, nil, error)
                        }
                    }
                }

                for await (feedURL, result, error) in group {
                    if let result = result {
                        successCount += 1
                        #if DEBUG
                        print("✅ Fetched \(feedURL): \(result.summary)")
                        #endif
                    } else if let error = error {
                        failedCount += 1
                        #if DEBUG
                        print("❌ Failed to fetch \(feedURL): \(error.localizedDescription)")
                        #endif
                    }
                }
            }
        }

        #if DEBUG
        print("📊 Feed fetch complete: \(successCount) succeeded, \(failedCount) failed")
        #endif
    }
}

// MARK: - Playlist Domain

enum PlaylistSortOption: String, CaseIterable {
    case recentlyUpdated = "Recently Updated"
    case title = "Title"
    case created = "Created"
}

enum PlaylistItemKind: Equatable {
    case episode
    case podcast
    case invalid
}

struct PlaylistContentSearchResults {
    let podcasts: [Podcast]
    let episodes: [Episode]

    static let empty = PlaylistContentSearchResults(podcasts: [], episodes: [])
}

enum PlaylistKind: String {
    case manual
    case smart
}

struct SmartPlaylistDefinition: Codable, Equatable {
    static let currentVersion = 3

    private static let migrationLog = Logger(subsystem: "com.audara.app", category: "smartPlaylistMigration")

    enum EpisodeStatus: String, Codable, CaseIterable {
        case all
        case new
        case unplayed
        case inProgress
        case favoriteEpisodes

        var displayName: String {
            switch self {
            case .all: return "All Episodes"
            case .new: return "New Episodes"
            case .unplayed: return "Unplayed"
            case .inProgress: return "In Progress"
            case .favoriteEpisodes: return "Favorite Episodes"
            }
        }
    }

    struct ShowScope: Codable, Equatable {
        enum Kind: String, Codable, CaseIterable {
            case allShows
            case favoriteShows
            case selectedPodcastIDs
        }

        var kind: Kind
        var podcastIDs: [UUID]

        static let allShows = ShowScope(kind: .allShows, podcastIDs: [])
        static let favoriteShows = ShowScope(kind: .favoriteShows, podcastIDs: [])

        static func selectedPodcastIDs(_ ids: [UUID]) -> ShowScope {
            ShowScope(kind: .selectedPodcastIDs, podcastIDs: ids)
        }

        var displayName: String {
            switch kind {
            case .allShows: return "All Podcasts"
            case .favoriteShows: return "Favorite Podcasts"
            case .selectedPodcastIDs: return podcastIDs.isEmpty ? "Selected Podcasts" : "\(podcastIDs.count) Selected"
            }
        }
    }

    enum ReleaseWindow: String, Codable, CaseIterable {
        case any
        case last24Hours
        case last7Days
        case last14Days
        case last30Days
        case last60Days
        case last120Days

        var displayName: String {
            switch self {
            case .any: return "Any Time"
            case .last24Hours: return "Last 24 Hours"
            case .last7Days: return "Last 7 Days"
            case .last14Days: return "Last 14 Days"
            case .last30Days: return "Last 30 Days"
            case .last60Days: return "Last 60 Days"
            case .last120Days: return "Last 120 Days"
            }
        }

        func cutoffDate(referenceDate: Date = Date()) -> Date? {
            let calendar = Calendar.current
            switch self {
            case .any:
                return nil
            case .last24Hours:
                return calendar.date(byAdding: .day, value: -1, to: referenceDate)
            case .last7Days:
                return calendar.date(byAdding: .day, value: -7, to: referenceDate)
            case .last14Days:
                return calendar.date(byAdding: .day, value: -14, to: referenceDate)
            case .last30Days:
                return calendar.date(byAdding: .day, value: -30, to: referenceDate)
            case .last60Days:
                return calendar.date(byAdding: .day, value: -60, to: referenceDate)
            case .last120Days:
                return calendar.date(byAdding: .day, value: -120, to: referenceDate)
            }
        }
    }

    enum Sort: String, Codable, CaseIterable {
        case newestFirst
        case oldestFirst
        case showTitleThenNewest

        var displayName: String {
            switch self {
            case .newestFirst: return "Newest First"
            case .oldestFirst: return "Oldest First"
            case .showTitleThenNewest: return "Podcast, Then Newest"
            }
        }
    }

    enum Field: String, Codable, CaseIterable, Identifiable {
        case episodeStatus
        case podcast
        case releaseDate
        case searchTerm
        case season

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .episodeStatus: return "Episode Status"
            case .podcast: return "Podcast"
            case .releaseDate: return "Release Date"
            case .searchTerm: return "Search Term"
            case .season: return "Season"
            }
        }
    }

    enum Operator: String, Codable, CaseIterable, Identifiable {
        case is_ = "is"
        case isNot = "isNot"
        case inLast = "inLast"
        case contains = "contains"
        case doesNotContain = "doesNotContain"

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .is_: return "is"
            case .isNot: return "is not"
            case .inLast: return "in the last"
            case .contains: return "contains"
            case .doesNotContain: return "does not contain"
            }
        }

        /// Which operators are valid for a given field.
        static func valid(for field: Field) -> [Operator] {
            switch field {
            case .episodeStatus: return [.is_, .isNot]
            case .podcast: return [.is_, .isNot]
            case .releaseDate: return [.inLast]
            case .searchTerm: return [.contains, .doesNotContain]
            case .season: return [.is_, .isNot]
            }
        }
    }

    /// Free-text search criterion. Matches via case/diacritic-insensitive
    /// `CONTAINS` against the chosen target field(s) on the `Episode` entity.
    /// `text` is validated non-empty at resolve time; the UI prevents saving
    /// an empty term.
    struct SearchTermValue: Codable, Equatable {
        enum Target: String, Codable, CaseIterable, Identifiable {
            case title
            case description
            case podcastName
            case author
            case anywhere

            var id: String { rawValue }

            var displayName: String {
                switch self {
                case .title: return "Title"
                case .description: return "Description"
                case .podcastName: return "Podcast Name"
                case .author: return "Author"
                case .anywhere: return "Anywhere"
                }
            }
        }

        var text: String
        var target: Target

        init(text: String = "", target: Target = .anywhere) {
            self.text = text
            self.target = target
        }
    }

    /// Value adapts to field+operator. Booleans (New/Unplayed/In Progress/Favorite)
    /// carry no extra value; releaseDate carries a day count; podcast carries a scope;
    /// searchTerm carries free text + a target; season carries an integer.
    enum RuleValue: Codable, Equatable {
        case episodeStatus(EpisodeStatus)
        case showScope(ShowScope)
        case releaseWindow(ReleaseWindow)
        case searchTerm(SearchTermValue)
        case season(Int)

        private enum CodingKeys: String, CodingKey {
            case type
            case value
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let type = try container.decode(String.self, forKey: .type)
            switch type {
            case "episodeStatus":
                self = .episodeStatus(try container.decode(EpisodeStatus.self, forKey: .value))
            case "showScope":
                self = .showScope(try container.decode(ShowScope.self, forKey: .value))
            case "releaseWindow":
                self = .releaseWindow(try container.decode(ReleaseWindow.self, forKey: .value))
            case "searchTerm":
                self = .searchTerm(try container.decode(SearchTermValue.self, forKey: .value))
            case "season":
                self = .season(try container.decode(Int.self, forKey: .value))
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .type, in: container,
                    debugDescription: "Unknown RuleValue type: \(type)"
                )
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .episodeStatus(let status):
                try container.encode("episodeStatus", forKey: .type)
                try container.encode(status, forKey: .value)
            case .showScope(let scope):
                try container.encode("showScope", forKey: .type)
                try container.encode(scope, forKey: .value)
            case .releaseWindow(let window):
                try container.encode("releaseWindow", forKey: .type)
                try container.encode(window, forKey: .value)
            case .searchTerm(let value):
                try container.encode("searchTerm", forKey: .type)
                try container.encode(value, forKey: .value)
            case .season(let number):
                try container.encode("season", forKey: .type)
                try container.encode(number, forKey: .value)
            }
        }
    }

    struct Rule: Codable, Equatable, Identifiable {
        let id: UUID
        var field: Field
        var `operator`: Operator
        var value: RuleValue

        init(field: Field, operator: Operator, value: RuleValue, id: UUID = UUID()) {
            self.id = id
            self.field = field
            self.operator = `operator`
            self.value = value
        }

        /// Stable, unambiguous summary string for chip labels and accessibility.
        /// `inLast` collapses into the window label; `is_`/`isNot` are preserved.
        var summaryText: String {
            switch (field, `operator`, value) {
            case (.releaseDate, _, .releaseWindow(let window)):
                return window.displayName
            case (.episodeStatus, .is_, .episodeStatus(let status)):
                return "is \(status.displayName)"
            case (.episodeStatus, .isNot, .episodeStatus(let status)):
                return "is not \(status.displayName)"
            case (.podcast, .is_, .showScope(let scope)):
                return "is \(scope.displayName)"
            case (.podcast, .isNot, .showScope(let scope)):
                return "is not \(scope.displayName)"
            case (.searchTerm, .contains, .searchTerm(let term)):
                return "\(term.target.displayName) contains \"\(term.text)\""
            case (.searchTerm, .doesNotContain, .searchTerm(let term)):
                return "\(term.target.displayName) does not contain \"\(term.text)\""
            case (.season, .is_, .season(let number)):
                return "Season \(number)"
            case (.season, .isNot, .season(let number)):
                return "not Season \(number)"
            default:
                return ""
            }
        }

        private enum CodingKeys: String, CodingKey {
            case id, field
            case `operator` = "operator"
            case value
        }
    }

    static let allowedLimits = [25, 50, 100, 200]

    var version: Int
    var rules: [Rule]
    var sort: Sort
    var limit: Int

    /// Transient flag set during decode when the payload's version is newer than
    /// `currentVersion`. Not encoded. Not part of `Equatable`.
    var fromNewerVersion: Bool

    init(
        rules: [Rule],
        sort: Sort = .newestFirst,
        limit: Int = 50,
        version: Int = SmartPlaylistDefinition.currentVersion,
        fromNewerVersion: Bool = false
    ) {
        self.version = version
        self.rules = rules
        self.sort = sort
        self.limit = SmartPlaylistDefinition.normalizedLimit(limit)
        self.fromNewerVersion = fromNewerVersion
    }

    // MARK: - Codable (v1→v2 migration + unknown-version fallback)

    private enum CodingKeys: String, CodingKey {
        case version
        case rules
        case sort
        case limit
        // v1 keys (for migration)
        case episodeStatus
        case showScope
        case releaseWindow
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.version = SmartPlaylistDefinition.currentVersion
        self.fromNewerVersion = version > SmartPlaylistDefinition.currentVersion

        if fromNewerVersion {
            Self.migrationLog.warning(
                "Decoding smart playlist from newer version \(version); current is \(Self.currentVersion). Falling back to best-effort decode."
            )
        }

        if version >= 2 {
            // v2+ — decode the rules array (best effort for future versions).
            // v3 adds searchTerm/season RuleValue cases; v2 payloads decode
            // unchanged because the new cases simply don't appear in old data.
            if let rules = try? container.decode([Rule].self, forKey: .rules) {
                self.rules = rules
            } else if fromNewerVersion {
                // Future version with incompatible rules format — try v1 fields
                self.rules = Self.synthesizeRulesFromV1Payload(container)
            } else {
                // Corrupted payload — empty fallback
                self.rules = []
            }
        } else {
            // v1 — synthesize from flat fields
            self.rules = Self.synthesizeRulesFromV1Payload(container)
        }

        self.sort = (try? container.decode(Sort.self, forKey: .sort)) ?? .newestFirst
        self.limit = Self.normalizedLimit(
            (try? container.decode(Int.self, forKey: .limit)) ?? 50
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        try container.encode(rules, forKey: .rules)
        try container.encode(sort, forKey: .sort)
        try container.encode(limit, forKey: .limit)
        // fromNewerVersion is transient — not encoded
    }

    static func == (lhs: SmartPlaylistDefinition, rhs: SmartPlaylistDefinition) -> Bool {
        lhs.version == rhs.version &&
        lhs.rules == rhs.rules &&
        lhs.sort == rhs.sort &&
        lhs.limit == rhs.limit
    }

    // MARK: - Migration helpers

    private static func synthesizeRulesFromV1Payload(
        _ container: KeyedDecodingContainer<CodingKeys>
    ) -> [Rule] {
        var rules: [Rule] = []
        let episodeStatus = (try? container.decode(EpisodeStatus.self, forKey: .episodeStatus)) ?? .all
        if episodeStatus != .all {
            rules.append(Rule(field: .episodeStatus, operator: .is_, value: .episodeStatus(episodeStatus)))
        }
        let showScope = (try? container.decode(ShowScope.self, forKey: .showScope)) ?? .allShows
        if showScope.kind != .allShows {
            rules.append(Rule(field: .podcast, operator: .is_, value: .showScope(showScope)))
        }
        let releaseWindow = (try? container.decode(ReleaseWindow.self, forKey: .releaseWindow)) ?? .any
        if releaseWindow != .any {
            rules.append(Rule(field: .releaseDate, operator: .inLast, value: .releaseWindow(releaseWindow)))
        }
        return rules
    }

    // MARK: - Normalization & Validation

    /// Returns a normalized copy, resetting invalid operator/value combinations
    /// to the field's default value and clamping limit.
    func normalized() -> SmartPlaylistDefinition {
        var copy = self
        copy.rules = rules.map { rule in
            var r = rule
            let validOps = Operator.valid(for: r.field)
            if !validOps.contains(r.operator) {
                r.operator = validOps.first ?? .is_
            }
            r.value = Self.normalizedValue(for: r.field, currentValue: r.value)
            // Disallow isNot + selectedPodcastIDs (v1 restriction per plan §4)
            if r.field == .podcast, r.operator == .isNot,
               case .showScope(let scope) = r.value, scope.kind == .selectedPodcastIDs {
                r.operator = .is_
            }
            return r
        }
        copy.limit = Self.normalizedLimit(copy.limit)
        return copy
    }

    private static func normalizedValue(for field: Field, currentValue: RuleValue) -> RuleValue {
        switch (field, currentValue) {
        case (.episodeStatus, .episodeStatus):
            return currentValue
        case (.podcast, .showScope):
            return currentValue
        case (.releaseDate, .releaseWindow):
            return currentValue
        case (.searchTerm, .searchTerm):
            return currentValue
        case (.season, .season):
            return currentValue
        case (.episodeStatus, _):
            return .episodeStatus(.new)
        case (.podcast, _):
            return .showScope(.allShows)
        case (.releaseDate, _):
            return .releaseWindow(.last30Days)
        case (.searchTerm, _):
            return .searchTerm(SearchTermValue(text: "", target: .anywhere))
        case (.season, _):
            return .season(1)
        }
    }

    /// Throws if the definition contains unsavable rules, such as multiple
    /// podcast-scope rules in v1 or a field/value mismatch after corrupted JSON.
    func validate() throws {
        let podcastRules = rules.filter { $0.field == .podcast }
        guard podcastRules.count <= 1 else { throw PlaylistServiceError.invalidSmartRules }

        for rule in rules {
            let valueMatchesField: Bool
            switch (rule.field, rule.value) {
            case (.episodeStatus, .episodeStatus): valueMatchesField = true
            case (.podcast, .showScope): valueMatchesField = true
            case (.releaseDate, .releaseWindow): valueMatchesField = true
            case (.searchTerm, .searchTerm): valueMatchesField = true
            case (.season, .season): valueMatchesField = true
            default: valueMatchesField = false
            }
            guard valueMatchesField else { throw PlaylistServiceError.invalidSmartRules }

            guard Operator.valid(for: rule.field).contains(rule.operator) else {
                throw PlaylistServiceError.invalidSmartRules
            }

            // Disallow isNot + selectedPodcastIDs (v1 restriction per plan §4)
            if rule.field == .podcast, rule.operator == .isNot,
               case .showScope(let scope) = rule.value, scope.kind == .selectedPodcastIDs {
                throw PlaylistServiceError.invalidSmartRules
            }

            // No-op values (.all / .any) should not appear in v2+ rules
            if case .episodeStatus(.all) = rule.value { throw PlaylistServiceError.invalidSmartRules }
            if case .releaseWindow(.any) = rule.value { throw PlaylistServiceError.invalidSmartRules }

            // Search term must be non-empty (an empty term is a no-op).
            if case .searchTerm(let term) = rule.value {
                let trimmed = term.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw PlaylistServiceError.invalidSmartRules }
            }

            // Season must be a non-negative integer.
            if case .season(let number) = rule.value, number < 0 {
                throw PlaylistServiceError.invalidSmartRules
            }
        }
    }

    // MARK: - Summary & Badge

    var summary: String {
        var parts = rules.map(\.summaryText).filter { !$0.isEmpty }
        parts.append(sort.displayName)
        return parts.joined(separator: " · ")
    }

    /// True only when the definition positively includes `Episode Status is New`.
    /// Negated or absent new rules continue showing the badge.
    var suppressesNewBadge: Bool {
        rules.contains {
            $0.field == .episodeStatus &&
            $0.operator == .is_ &&
            $0.value == .episodeStatus(.new)
        }
    }

    static func normalizedLimit(_ rawValue: Int) -> Int {
        allowedLimits.contains(rawValue) ? rawValue : 50
    }

    var dependencyMask: SmartPlaylistDependency {
        rules.reduce(into: SmartPlaylistDependency()) { result, rule in
            result.formUnion(rule.dependencyMask)
        }
    }

    /// Builds the seeded `SmartPlaylistDefinition` for the `onDeck` system
    /// playlist: unplayed episodes from selected podcasts, released in the last
    /// 120 days, newest first, global cap 50. `podcastIDs` carries harvested
    /// opt-ins (empty for fresh installs and users who had everything off).
    static func onDeckDefinition(podcastIDs: [UUID]) -> SmartPlaylistDefinition {
        SmartPlaylistDefinition(
            rules: [
                .init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.unplayed)),
                .init(field: .releaseDate, operator: .inLast, value: .releaseWindow(.last120Days)),
                .init(field: .podcast, operator: .is_, value: .showScope(.selectedPodcastIDs(podcastIDs)))
            ],
            limit: 50
        )
    }

    /// Fresh-install `onDeck` definition scoped to `.allShows`, so every
    /// subscribed podcast contributes to On Deck automatically without the user
    /// having to opt each show in. This is the default for users with no legacy
    /// `Podcast.includeInOnDeck` opt-ins to harvest; upgrading users who had
    /// specific shows selected keep their `selectedPodcastIDs` scope via the
    /// harvest path in `seedDefaultSmartPlaylistsIfNeeded`.
    static func onDeckAllShowsDefinition() -> SmartPlaylistDefinition {
        SmartPlaylistDefinition(
            rules: [
                .init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.unplayed)),
                .init(field: .releaseDate, operator: .inLast, value: .releaseWindow(.last120Days)),
                .init(field: .podcast, operator: .is_, value: .showScope(.allShows))
            ],
            limit: 50
        )
    }

    /// Carries forward the existing `.podcast` show-scope rule from an existing
    /// `SmartPlaylistDefinition` into this one, whatever its kind (`.allShows`,
    /// `.favoriteShows`, or `.selectedPodcastIDs`). Used by the in-place re-seed
    /// path so an already-seeded `onDeck` playlist keeps its scope if the seed
    /// latch is ever bumped and seeding re-runs — preserving both migrated
    /// `podcastIDs` and the fresh-install `.allShows` default (plan §4/§6).
    mutating func preserveOnDeckPodcastIDs(from existing: SmartPlaylistDefinition) {
        func podcastScope(in rules: [Rule]) -> ShowScope? {
            guard case .showScope(let scope) = rules
                .first(where: { $0.field == .podcast })?.value else { return nil }
            return scope
        }

        guard let existingScope = podcastScope(in: existing.rules),
              let preservedIndex = rules.firstIndex(where: { $0.field == .podcast }) else { return }

        rules[preservedIndex].value = .showScope(existingScope)
    }

    /// Rewrites an empty `selectedPodcastIDs` `.podcast` scope to `.allShows`.
    /// No-op for `.allShows`, `.favoriteShows`, or any non-empty
    /// `selectedPodcastIDs` scope (a genuine user opt-in). Used by the in-place
    /// re-seed path to fix installs whose On Deck was seeded with an empty
    /// selection and therefore never populated.
    mutating func upgradeEmptyOnDeckScopeToAllShows() {
        guard let index = rules.firstIndex(where: { $0.field == .podcast }),
              case .showScope(let scope) = rules[index].value,
              scope.kind == .selectedPodcastIDs,
              scope.podcastIDs.isEmpty else { return }

        rules[index].value = .showScope(.allShows)
    }
}

struct SmartPlaylistDependency: OptionSet {
    let rawValue: Int

    static let playbackProgress = SmartPlaylistDependency(rawValue: 1 << 0)
    static let playedState = SmartPlaylistDependency(rawValue: 1 << 1)
    static let episodeFavorite = SmartPlaylistDependency(rawValue: 1 << 2)
    static let episodeMetadata = SmartPlaylistDependency(rawValue: 1 << 3)
    static let podcastFavorite = SmartPlaylistDependency(rawValue: 1 << 4)
    static let podcastMetadata = SmartPlaylistDependency(rawValue: 1 << 5)
    static let releaseWindow = SmartPlaylistDependency(rawValue: 1 << 6)
}

extension SmartPlaylistDefinition.Rule {
    var dependencyMask: SmartPlaylistDependency {
        switch (field, value) {
        case (.episodeStatus, .episodeStatus(.inProgress)):
            return [.playbackProgress, .playedState]
        case (.episodeStatus, .episodeStatus(.favoriteEpisodes)):
            return [.episodeFavorite, .playedState]
        case (.episodeStatus, .episodeStatus):
            return .playedState
        case (.podcast, .showScope(let scope)):
            return scope.kind == .favoriteShows ? .podcastFavorite : .podcastMetadata
        case (.releaseDate, .releaseWindow):
            return .releaseWindow
        case (.searchTerm, .searchTerm(let term)):
            switch term.target {
            case .podcastName, .author:
                return .podcastMetadata
            case .anywhere:
                return [.episodeMetadata, .podcastMetadata]
            case .title, .description:
                return .episodeMetadata
            }
        case (.season, .season):
            return .episodeMetadata
        default:
            return []
        }
    }
}

enum SmartPlaylistChangeReason: String {
    case ruleChange
    case episodePlaybackProgress
    case episodePlaybackCompleted
    case episodePlaybackState
    case episodeFavorite
    case episodeMetadata
    case podcastFavorite
    case podcastMetadata
    case feedRefresh
    case dataImport
    case timeWindow
}

enum SmartPlaylistInvalidationTarget {
    case all
    case playlists(Set<NSManagedObjectID>)

    var isEmpty: Bool {
        switch self {
        case .all:
            return false
        case .playlists(let ids):
            return ids.isEmpty
        }
    }
}

struct SmartPlaylistSnapshot {
    let playlistID: NSManagedObjectID
    let episodeIDs: [NSManagedObjectID]
    let builtAt: Date
    let contentVersion: Int64

    func episodes(in context: NSManagedObjectContext) -> [Episode] {
        episodeIDs.compactMap { objectID in
            try? context.existingObject(with: objectID) as? Episode
        }
    }
}

extension Notification.Name {
    static let smartPlaylistContentDidChange = Notification.Name("smartPlaylistContentDidChange")
}

@MainActor
final class SmartPlaylistInvalidationCenter {
    static let shared = SmartPlaylistInvalidationCenter()

    static let contentVersionUserInfoKey = "contentVersion"
    static let invalidatesAllUserInfoKey = "invalidatesAll"
    static let playlistIDsUserInfoKey = "playlistIDs"

    private let log = Logger(subsystem: "com.audara.app", category: "smartPlaylistInvalidation")
    private(set) var contentVersion: Int64 = 0
    private var dependenciesByPlaylist: [NSManagedObjectID: SmartPlaylistDependency] = [:]
    private var reconciliationTask: Task<Void, Never>?
    private var reconciliationGeneration = 0
    private var lastProgressInvalidationAt: Date = .distantPast
    let progressInvalidationInterval: TimeInterval = 5
    #if DEBUG
    private(set) var lastInvalidationTarget: SmartPlaylistInvalidationTarget?
    #endif

    private init() {}

    func rebuildIndex(from playlists: [Playlist]) {
        dependenciesByPlaylist = playlists.reduce(into: [:]) { result, playlist in
            guard playlist.isSmartPlaylist, let definition = playlist.smartDefinition else { return }
            result[playlist.objectID] = definition.dependencyMask
        }
    }

    func notifyContentChanged(_ reason: SmartPlaylistChangeReason) {
        notifyContentChanged(reason, target: target(for: reason))
    }

    func notifyContentChanged(_ reason: SmartPlaylistChangeReason, target: SmartPlaylistInvalidationTarget) {
        let resolvedTarget = throttledTargetIfNeeded(target, reason: reason)
        guard !resolvedTarget.isEmpty else { return }

        contentVersion += 1
        #if DEBUG
        lastInvalidationTarget = resolvedTarget
        #endif
        log.debug("smart playlist invalidation reason=\(reason.rawValue, privacy: .public) version=\(self.contentVersion, privacy: .public)")

        NotificationCenter.default.post(
            name: .smartPlaylistContentDidChange,
            object: self,
            userInfo: userInfo(for: resolvedTarget)
        )

        invalidateWatchCachesAndEligibility(reason: reason)
    }

    nonisolated static func notifyFromAnyThread(_ reason: SmartPlaylistChangeReason) {
        Task { @MainActor in
            SmartPlaylistInvalidationCenter.shared.notifyContentChanged(reason)
        }
    }

    #if DEBUG
    func resetForTesting() {
        reconciliationTask?.cancel()
        reconciliationTask = nil
        reconciliationGeneration += 1
        contentVersion = 0
        dependenciesByPlaylist.removeAll()
        lastProgressInvalidationAt = .distantPast
        lastInvalidationTarget = nil
    }
    #endif

    private func target(for reason: SmartPlaylistChangeReason) -> SmartPlaylistInvalidationTarget {
        switch reason {
        case .episodePlaybackProgress:
            return playlists(dependingOn: .playbackProgress)
        case .timeWindow:
            return playlists(dependingOn: .releaseWindow)
        case .ruleChange, .episodePlaybackCompleted, .episodePlaybackState, .episodeFavorite,
             .episodeMetadata, .podcastFavorite, .podcastMetadata, .feedRefresh, .dataImport:
            return .all
        }
    }

    private func playlists(dependingOn dependency: SmartPlaylistDependency) -> SmartPlaylistInvalidationTarget {
        let ids = dependenciesByPlaylist.reduce(into: Set<NSManagedObjectID>()) { result, entry in
            if entry.value.contains(dependency) {
                result.insert(entry.key)
            }
        }
        return .playlists(ids)
    }

    private func throttledTargetIfNeeded(
        _ target: SmartPlaylistInvalidationTarget,
        reason: SmartPlaylistChangeReason
    ) -> SmartPlaylistInvalidationTarget {
        guard reason == .episodePlaybackProgress else { return target }
        let now = Date()
        guard now.timeIntervalSince(lastProgressInvalidationAt) >= progressInvalidationInterval else {
            return .playlists([])
        }
        lastProgressInvalidationAt = now
        return target
    }

    private func userInfo(for target: SmartPlaylistInvalidationTarget) -> [String: Any] {
        switch target {
        case .all:
            return [
                Self.contentVersionUserInfoKey: contentVersion,
                Self.invalidatesAllUserInfoKey: true
            ]
        case .playlists(let ids):
            return [
                Self.contentVersionUserInfoKey: contentVersion,
                Self.invalidatesAllUserInfoKey: false,
                Self.playlistIDsUserInfoKey: ids
            ]
        }
    }

    private func invalidateWatchCachesAndEligibility(reason: SmartPlaylistChangeReason) {
        let watchManager = WatchConnectivityManager.shared
        watchManager.invalidateOnDeckCache()
        watchManager.invalidatePlaylistsCache()

        guard reason != .episodePlaybackProgress else { return }
        watchManager.sendAuthoritativeLibraryList()
        guard reconciliationTask == nil else { return }
        reconciliationGeneration += 1
        let generation = reconciliationGeneration
        reconciliationTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            WatchSyncCoordinator.shared.recomputePlaylistSyncEligibility()
            await WatchSyncCoordinator.shared.ensurePreferredEpisodeSyncsAreQueued()
            if generation == reconciliationGeneration { reconciliationTask = nil }
        }
    }
}

enum SmartPlaylistSystemKey: String, CaseIterable {
    case newEpisodes = "newEpisodes"
    case inProgress = "inProgress"
    case favoriteEpisodes = "favoriteEpisodes"
    case onDeck = "onDeck"

    var title: String {
        switch self {
        case .newEpisodes: return "New Episodes"
        case .inProgress: return "In Progress"
        case .favoriteEpisodes: return "Favorite Episodes"
        case .onDeck: return "On Deck"
        }
    }

    /// Resolves the latest episodes for this system playlist, returning an
    /// empty list when the playlist is missing or its definition is invalid
    /// (e.g. before seeding has run). Used by watch-sync, storage, and
    /// download-readiness consumers that previously routed through
    /// `OnDeckPolicy.resolvedOnDeckEpisodes`. (Phase 10 — replaces the
    /// now-deleted `OnDeckPolicy` surface.)
    func resolveEpisodes(in context: NSManagedObjectContext, maxLimit: Int? = 50, caller: PlaylistResolutionCaller = .other) -> [Episode] {
        let request: NSFetchRequest<Playlist> = Playlist.fetchRequest()
        request.predicate = NSPredicate(format: "systemKey == %@", rawValue)
        request.fetchLimit = 1
        guard let playlist = try? context.fetch(request).first,
              let definition = playlist.smartDefinition else { return [] }
        let episodes = (try? SmartPlaylistResolver.resolve(definition, in: context, maxLimit: maxLimit, caller: caller)) ?? []
        // Archived episodes are excluded from every queue surface, not just On Deck:
        // the Watch "Remove" swipe archives an episode to dismiss it from the user's
        // queues without marking it played, and that dismissal must hold everywhere.
        // The flag stays a post-fetch filter rather than a rule so it remains out of
        // the user-facing smart-playlist rule vocabulary.
        return episodes.filter { !$0.isArchivedFromOnDeck }
    }

    /// Object-ID set form of `resolveEpisodes(in:)`.
    func resolveEpisodeIDs(in context: NSManagedObjectContext) -> Set<NSManagedObjectID> {
        Set(resolveEpisodes(in: context).map(\.objectID))
    }

    var definition: SmartPlaylistDefinition {
        switch self {
        case .newEpisodes:
            return SmartPlaylistDefinition(
                rules: [.init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.new))],
                limit: 50
            )
        case .inProgress:
            return SmartPlaylistDefinition(
                rules: [.init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.inProgress))],
                limit: 50
            )
        case .favoriteEpisodes:
            return SmartPlaylistDefinition(
                rules: [.init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.favoriteEpisodes))],
                limit: 100
            )
        case .onDeck:
            // Renders On Deck's intent ("latest unplayed from selected shows")
            // with the existing rule vocabulary. `podcastIDs` is empty by default
            // on first launch; for upgrading users, the latch-bumped seeding
            // flow harvests `Podcast.includeInOnDeck == YES` opt-ins into
            // `selectedPodcastIDs`, and the in-place update path preserves
            // existing `podcastIDs` (plan §3/§4).
            return SmartPlaylistDefinition.onDeckDefinition(podcastIDs: [])
        }
    }
}

enum PlaylistResolutionCaller: String {
    case home, playlistSummary, playlistDetail, watchEligibility, readiness, trim, watchPayload, other
}

enum SmartPlaylistResolver {
    private static let log = Logger(subsystem: "com.audara.app", category: "smartPlaylist")

    /// How long a just-played episode continues to appear in a user-facing
    /// "unplayed"/"new" list before it drops out. This keeps an episode from
    /// vanishing the instant it's marked played, giving a brief greyed-out
    /// "on its way out" window. Only display surfaces opt into the grace
    /// (see `playedGrace:` callers); sync/download/queue consumers pass `nil`
    /// so they treat played as immediately gone.
    static let displayedPlayedGrace: TimeInterval = 5 * 60

    /// - Parameter excludeArchivedFromOnDeck: When `true`, episodes dismissed via the
    ///   On Deck "Remove" swipe (`isArchivedFromOnDeck`) are filtered out. Opt-in so the
    ///   dismissal stays scoped to queue surfaces and never hides an episode from a
    ///   user-authored smart playlist that matches it. Applied as a fetch predicate
    ///   rather than a post-fetch filter so `fetchLimit` counts only visible episodes.
    static func resolve(
        _ definition: SmartPlaylistDefinition,
        in context: NSManagedObjectContext,
        maxLimit: Int? = nil,
        playedGrace: TimeInterval? = nil,
        excludeArchivedFromOnDeck: Bool = false,
        caller: PlaylistResolutionCaller = .other
    ) throws -> [Episode] {
        let started = UITimings.now()
        let lane = Thread.isMainThread ? "main" : "background"
        var outcome = PerformanceOutcome.failure
        var resultCount = 0
        defer {
            if UITimings.isActive {
                let crossed = PerformanceClock.crossedBackground(since: started)
                RemoteTelemetry.record("playlist.resolve." + caller.rawValue + "." + lane,
                                       seconds: UITimings.now() - started,
                                       outcome: crossed ? .incomplete : outcome, items: resultCount, budgetMs: lane == "main" ? 16 : 100,
                                       includeDuration: !crossed,
                                       work: [lane == "main" ? "mainCalls" : "backgroundCalls": 1,
                                              "backgroundCrossings": crossed ? 1 : 0])
            }
        }

        let request: NSFetchRequest<Episode> = Episode.fetchRequest()
        request.predicate = try predicate(
            for: definition,
            playedGrace: playedGrace,
            excludeArchivedFromOnDeck: excludeArchivedFromOnDeck
        )
        request.sortDescriptors = sortDescriptors(for: definition.sort)
        request.relationshipKeyPathsForPrefetching = ["podcast", "watchSyncState"]
        request.fetchBatchSize = 100
        request.fetchLimit = min(definition.limit, maxLimit ?? definition.limit)
        let episodes = try context.fetch(request)
        resultCount = episodes.count
        outcome = .success
        return episodes
    }

    private static func predicate(
        for definition: SmartPlaylistDefinition,
        playedGrace: TimeInterval? = nil,
        excludeArchivedFromOnDeck: Bool = false
    ) throws -> NSPredicate {
        try definition.validate()
        // Base predicates: exclude orphaned episodes.
        // The `podcast != nil` guard is critical for `isNot` rules — without it,
        // NOT (podcast.id IN [ids]) would include orphaned episodes with nil podcast.
        var predicates: [NSPredicate] = [
            NSPredicate(format: "podcast != nil AND podcast.subscribed != nil")
        ]

        if excludeArchivedFromOnDeck {
            predicates.append(NSPredicate(format: "isArchivedFromOnDeck == NO"))
        }

        for rule in definition.rules {
            predicates.append(predicate(for: rule, playedGrace: playedGrace))
        }

        return NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
    }

    private static func predicate(
        for rule: SmartPlaylistDefinition.Rule,
        playedGrace: TimeInterval? = nil
    ) -> NSPredicate {
        let base: NSPredicate
        switch (rule.field, rule.value) {
        case (.episodeStatus, .episodeStatus(let status)):
            base = predicate(for: status, playedGrace: playedGrace)
        case (.podcast, .showScope(let scope)):
            base = predicate(for: scope)
        case (.releaseDate, .releaseWindow(let window)):
            base = predicate(for: window)
        case (.searchTerm, .searchTerm(let term)):
            // searchTerm uses contains/doesNotContain (not is_/isNot), so the
            // negation is applied here rather than by the isNot wrapper below.
            let containsPredicate = predicate(for: term)
            base = rule.operator == .doesNotContain
                ? NSCompoundPredicate(notPredicateWithSubpredicate: containsPredicate)
                : containsPredicate
        case (.season, .season(let number)):
            base = NSPredicate(format: "seasonNumber == %d", number)
        default:
            // Cannot fire on a validated definition (validate() is the single source of truth).
            base = NSPredicate(value: true)
        }
        return rule.operator == .isNot
            ? NSCompoundPredicate(notPredicateWithSubpredicate: base)
            : base
    }

    private static func predicate(
        for status: SmartPlaylistDefinition.EpisodeStatus,
        playedGrace: TimeInterval? = nil
    ) -> NSPredicate {
        switch status {
        case .all:
            return NSPredicate(value: true)
        case .new:
            return NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "isNew == YES"),
                unplayedPredicate(playedGrace: playedGrace)
            ])
        case .unplayed:
            return unplayedPredicate(playedGrace: playedGrace)
        case .inProgress:
            return NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(
                    format: "currentTime > 0 AND (duration == 0 OR currentTime < duration * %f)",
                    PlaybackCompletionPolicy.podcastCompletionThreshold
                ),
                unplayedPredicate(playedGrace: playedGrace)
            ])
        case .favoriteEpisodes:
            return NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "isFavorite == YES"),
                unplayedPredicate(playedGrace: playedGrace)
            ])
        }
    }

    /// The "counts as unplayed for list purposes" clause. Without a grace
    /// interval this is simply `isPlayed == NO`. With one, an episode also
    /// qualifies while it was played within the grace window (`playedDate`
    /// newer than the cutoff), so it lingers briefly instead of vanishing
    /// the instant it's marked played.
    private static func unplayedPredicate(playedGrace: TimeInterval?) -> NSPredicate {
        let unplayed = NSPredicate(format: "isPlayed == NO")
        guard let playedGrace, playedGrace > 0 else {
            return unplayed
        }
        let cutoff = Date().addingTimeInterval(-playedGrace)
        let recentlyPlayed = NSPredicate(format: "isPlayed == YES AND playedDate != nil AND playedDate >= %@", cutoff as NSDate)
        return NSCompoundPredicate(orPredicateWithSubpredicates: [unplayed, recentlyPlayed])
    }

    private static func predicate(for scope: SmartPlaylistDefinition.ShowScope) -> NSPredicate {
        switch scope.kind {
        case .allShows:
            return NSPredicate(value: true)
        case .favoriteShows:
            return NSPredicate(format: "podcast.isFavorite == YES")
        case .selectedPodcastIDs:
            return NSPredicate(format: "podcast.id IN %@", scope.podcastIDs)
        }
    }

    private static func predicate(for window: SmartPlaylistDefinition.ReleaseWindow) -> NSPredicate {
        guard let cutoff = window.cutoffDate() else {
            return NSPredicate(value: true)
        }
        return NSPredicate(format: "pubDate >= %@", cutoff as NSDate)
    }

    /// Case/diacritic-insensitive substring match against the chosen target
    /// field(s) on the `Episode` entity. Reuses the `CONTAINS[cd]` idiom used by
    /// `searchSubscribedEpisodes` / `searchPlaylistContent`. Optional attributes
    /// (`desc`, `podcast.author`) simply fail to match when nil.
    private static func predicate(for term: SmartPlaylistDefinition.SearchTermValue) -> NSPredicate {
        let text = term.text
        switch term.target {
        case .title:
            return NSPredicate(format: "title CONTAINS[cd] %@", text)
        case .description:
            return NSPredicate(format: "desc CONTAINS[cd] %@", text)
        case .podcastName:
            return NSPredicate(format: "podcast.title CONTAINS[cd] %@", text)
        case .author:
            return NSPredicate(format: "podcast.author CONTAINS[cd] %@", text)
        case .anywhere:
            return NSCompoundPredicate(orPredicateWithSubpredicates: [
                NSPredicate(format: "title CONTAINS[cd] %@", text),
                NSPredicate(format: "desc CONTAINS[cd] %@", text),
                NSPredicate(format: "podcast.title CONTAINS[cd] %@", text),
                NSPredicate(format: "podcast.author CONTAINS[cd] %@", text)
            ])
        }
    }

    private static func sortDescriptors(for sort: SmartPlaylistDefinition.Sort) -> [NSSortDescriptor] {
        switch sort {
        case .newestFirst:
            return [
                NSSortDescriptor(key: "pubDate", ascending: false),
                NSSortDescriptor(key: "title", ascending: true)
            ]
        case .oldestFirst:
            return [
                NSSortDescriptor(key: "pubDate", ascending: true),
                NSSortDescriptor(key: "title", ascending: true)
            ]
        case .showTitleThenNewest:
            return [
                NSSortDescriptor(key: "podcast.title", ascending: true),
                NSSortDescriptor(key: "pubDate", ascending: false),
                NSSortDescriptor(key: "title", ascending: true)
            ]
        }
    }

    /// Returns up to `maxDistinct` podcasts with artwork, sampled from a small batch of
    /// matching episodes. Avoids materializing the full limited episode set just for the icon.
    static func resolveArtworkPodcasts(
        _ definition: SmartPlaylistDefinition,
        in context: NSManagedObjectContext,
        maxDistinct: Int = 4,
        sampleLimit: Int = 20
    ) -> [Podcast] {
        let request: NSFetchRequest<Episode> = Episode.fetchRequest()
        guard let predicate = try? predicate(for: definition) else {
            log.warning("resolveArtworkPodcasts: invalid smart playlist definition, returning []")
            return []
        }
        request.predicate = predicate
        request.sortDescriptors = sortDescriptors(for: definition.sort)
        request.relationshipKeyPathsForPrefetching = ["podcast"]
        request.fetchLimit = sampleLimit
        request.fetchBatchSize = sampleLimit
        guard let episodes = try? context.fetch(request) else { return [] }

        var seen = Set<NSManagedObjectID>()
        var result: [Podcast] = []
        for episode in episodes {
            guard let podcast = episode.podcast else { continue }
            let id = podcast.objectID
            if seen.contains(id) { continue }
            guard podcast.artworkData != nil || podcast.artworkURL != nil else { continue }
            seen.insert(id)
            result.append(podcast)
            if result.count >= maxDistinct { break }
        }
        return result
    }

    /// Returns the count of matching episodes without materializing any objects.
    static func resolveCount(
        _ definition: SmartPlaylistDefinition,
        in context: NSManagedObjectContext
    ) -> Int {
        let request: NSFetchRequest<Episode> = Episode.fetchRequest()
        guard let predicate = try? predicate(for: definition) else {
            log.warning("resolveCount: invalid smart playlist definition, returning 0")
            return 0
        }
        request.predicate = predicate
        return (try? context.count(for: request)) ?? 0
    }
}

enum PlaylistServiceError: LocalizedError, Equatable {
    case emptyTitle
    case duplicateEpisode
    case duplicatePodcast
    case podcastHasNoEpisodes
    case invalidItem
    case missingObject
    case smartPlaylistReadOnly
    case invalidSmartRules

    var errorDescription: String? {
        switch self {
        case .emptyTitle:
            return "Playlist title can't be empty."
        case .duplicateEpisode:
            return "That episode is already in this playlist."
        case .duplicatePodcast:
            return "That show is already in this playlist."
        case .podcastHasNoEpisodes:
            return "This show has no episodes yet."
        case .invalidItem:
            return "Playlist items must reference either one episode or one show."
        case .missingObject:
            return "That playlist item is no longer available."
        case .smartPlaylistReadOnly:
            return "Smart Playlists are changed by editing their rules."
        case .invalidSmartRules:
            return "Smart Playlist rules could not be read."
        }
    }
}

extension Playlist {
    var playlistKind: PlaylistKind {
        PlaylistKind(rawValue: kind ?? PlaylistKind.manual.rawValue) ?? .manual
    }

    var isSmartPlaylist: Bool {
        playlistKind == .smart
    }

    /// True for app-seeded playlists (`SmartPlaylistSystemKey`), which the user
    /// can't delete and whose rules the app manages. Drives the "Built-In"
    /// section in the playlist library.
    var isSystemPlaylist: Bool {
        guard let systemKey else { return false }
        return SmartPlaylistSystemKey(rawValue: systemKey) != nil
    }

    var smartDefinition: SmartPlaylistDefinition? {
        guard isSmartPlaylist,
              let data = smartRulesJSON?.data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(SmartPlaylistDefinition.self, from: data)
    }

    /// Sort order only; the rules themselves are shown as chips in the detail header.
    var smartSortSummary: String? {
        smartDefinition?.sort.displayName
    }

    func resolvedSmartEpisodes(maxLimit: Int? = nil, caller: PlaylistResolutionCaller = .other) -> [Episode] {
        guard let definition = smartDefinition,
              let context = managedObjectContext else {
            return []
        }
        return (try? SmartPlaylistResolver.resolve(definition, in: context, maxLimit: maxLimit, caller: caller)) ?? []
    }

    var orderedItems: [PlaylistItem] {
        ((items as? Set<PlaylistItem>) ?? [])
            .filter { !$0.isDeleted && $0.managedObjectContext != nil }
            .sorted {
                if $0.sortOrder == $1.sortOrder {
                    return ($0.addedAt ?? .distantPast) < ($1.addedAt ?? .distantPast)
                }
                return $0.sortOrder < $1.sortOrder
            }
    }

    var playableItems: [PlaylistItem] {
        guard !isSmartPlaylist else { return [] }
        return orderedItems.filter { $0.resolvedKind != .invalid }
    }

    var itemCount: Int {
        let interval = PerformanceLogger.shared.beginInterval(
            "Playlist.itemCount",
            metadata: "playlist=\(displayTitle), isSmart=\(isSmartPlaylist)"
        )
        var resultCount = 0
        defer {
            PerformanceLogger.shared.endInterval(interval, result: "count=\(resultCount)")
        }

        if isSmartPlaylist {
            guard let definition = smartDefinition,
                  let context = managedObjectContext else {
                return 0
            }
            resultCount = SmartPlaylistResolver.resolveCount(definition, in: context)
            return resultCount
        }
        resultCount = orderedItems.count
        return resultCount
    }

    var displayTitle: String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled Playlist" : trimmed
    }

    /// Up to 4 distinct podcasts with artwork, used for the playlist icon collage.
    /// For smart playlists, samples a small batch of episodes (not the full limited set).
    var artworkPodcasts: [Podcast] {
        if isSmartPlaylist {
            guard let definition = smartDefinition,
                  let context = managedObjectContext else {
                return []
            }
            return SmartPlaylistResolver.resolveArtworkPodcasts(definition, in: context)
        }

        var seen = Set<NSManagedObjectID>()
        var result: [Podcast] = []
        for item in orderedItems {
            let podcast = item.podcast ?? item.episode?.podcast
            guard let podcast else { continue }
            let id = podcast.objectID
            if seen.contains(id) { continue }
            guard podcast.artworkData != nil || podcast.artworkURL != nil else { continue }
            seen.insert(id)
            result.append(podcast)
            if result.count >= 4 { break }
        }
        return result
    }

    var knownDuration: TimeInterval? {
        let interval = PerformanceLogger.shared.beginInterval(
            "Playlist.knownDuration",
            metadata: "playlist=\(displayTitle), isSmart=\(isSmartPlaylist)"
        )
        var result: TimeInterval?
        defer {
            let resultText = result.map { String(format: "duration=%.2f", $0) } ?? "duration=nil"
            PerformanceLogger.shared.endInterval(interval, result: resultText)
        }

        if isSmartPlaylist {
            let episodes = resolvedSmartEpisodes(caller: .playlistSummary)
            guard !episodes.isEmpty else {
                result = 0
                return result
            }
            var total: TimeInterval = 0
            for episode in episodes {
                if episode.duration > 0 {
                    total += episode.duration
                }
            }
            result = total
            return result
        }

        var total: TimeInterval = 0
        for item in orderedItems {
            guard let duration = item.knownDuration else { return nil }
            total += duration
        }
        result = total
        return result
    }
}

extension PlaylistItem {
    var resolvedKind: PlaylistItemKind {
        switch (episode != nil, podcast != nil) {
        case (true, false):
            return .episode
        case (false, true):
            return .podcast
        default:
            return .invalid
        }
    }

    var displayTitle: String {
        switch resolvedKind {
        case .episode:
            return episode?.title ?? "Missing Episode"
        case .podcast:
            return podcast?.title ?? "Missing Show"
        case .invalid:
            return "Unavailable Item"
        }
    }

    var displaySubtitle: String {
        switch resolvedKind {
        case .episode:
            return episode?.podcast?.title ?? "Episode"
        case .podcast:
            return "Whole show"
        case .invalid:
            return "No longer available"
        }
    }

    var knownDuration: TimeInterval? {
        switch resolvedKind {
        case .episode:
            guard let episode, episode.duration > 0 else { return nil }
            return episode.duration
        case .podcast:
            guard let podcast else { return nil }
            let episodes = PodcastEpisodeOrdering.playbackOrderedEpisodes(for: podcast)
            guard !episodes.isEmpty else { return 0 }
            var total: TimeInterval = 0
            for episode in episodes {
                guard episode.duration > 0 else { return nil }
                total += episode.duration
            }
            return total
        case .invalid:
            return nil
        }
    }
}

@MainActor
final class PlaylistService {
    static let defaultSmartPlaylistSeedVersionKey = "com.audara.defaultSmartPlaylistsSeedVersion"
    static let defaultSmartPlaylistSeedVersion = 4

    private let viewContext: NSManagedObjectContext

    init(viewContext: NSManagedObjectContext = PersistenceController.shared.viewContext) {
        self.viewContext = viewContext
    }

    /// Reads `Podcast.includeInOnDeck == YES` IDs from the given context. Used
    /// during the latch-bumped fresh seed of the `onDeck` system playlist to
    /// fold pre-retirement opt-ins into `selectedPodcastIDs` (plan §4). The
    /// attribute is still present in the schema during the transition phase; it
    /// is removed in the final schema-drop phase once no consumers remain.
    private func harvestOnDeckPodcastIDs(in context: NSManagedObjectContext) -> [UUID] {
        let request = NSFetchRequest<Podcast>(entityName: "Podcast")
        request.predicate = NSPredicate(format: "includeInOnDeck == YES")
        request.propertiesToFetch = ["id"]
        request.returnsObjectsAsFaults = true

        guard let podcasts = try? context.fetch(request) else { return [] }
        return podcasts.compactMap { $0.value(forKey: "id") as? UUID }
    }

    func fetchPlaylists(sort: PlaylistSortOption = .recentlyUpdated, searchText: String = "") throws -> [Playlist] {
        let interval = PerformanceLogger.shared.beginInterval(
            "PlaylistService.fetchPlaylists",
            metadata: "sort=\(sort.rawValue), searchLength=\(searchText.count)"
        )
        var resultCount = 0
        defer {
            PerformanceLogger.shared.endInterval(interval, result: "count=\(resultCount)")
        }

        let request: NSFetchRequest<Playlist> = Playlist.fetchRequest()
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            request.predicate = NSPredicate(format: "title CONTAINS[cd] %@", trimmed)
        }
        request.sortDescriptors = sortDescriptors(for: sort)
        let playlists = try viewContext.fetch(request)
        resultCount = playlists.count
        return playlists
    }

    @discardableResult
    func createPlaylist(title: String) throws -> Playlist {
        let trimmed = try normalizedTitle(title)
        let playlist = Playlist(context: viewContext)
        let now = Date()
        playlist.id = UUID()
        playlist.title = trimmed
        playlist.createdAt = now
        playlist.updatedAt = now
        playlist.kind = PlaylistKind.manual.rawValue
        try save()
        return playlist
    }

    @discardableResult
    func createSmartPlaylist(
        title: String,
        definition: SmartPlaylistDefinition,
        systemKey: SmartPlaylistSystemKey? = nil
    ) throws -> Playlist {
        let trimmed = try normalizedTitle(title)
        let playlist = Playlist(context: viewContext)
        let now = Date()
        playlist.id = UUID()
        playlist.title = trimmed
        playlist.createdAt = now
        playlist.updatedAt = now
        playlist.kind = PlaylistKind.smart.rawValue
        playlist.smartRulesJSON = try encodedRules(definition)
        playlist.systemKey = systemKey?.rawValue
        try save()
        return playlist
    }

    func updateSmartPlaylist(_ playlist: Playlist, definition: SmartPlaylistDefinition) throws {
        let playlist = try resolved(playlist)
        guard playlist.isSmartPlaylist else { throw PlaylistServiceError.invalidSmartRules }
        playlist.smartRulesJSON = try encodedRules(definition)
        playlist.updatedAt = Date()
        try save()
        notifySmartPlaylistRulesChanged()
    }

    /// Resolves a smart playlist's episodes for display.
    ///
    /// - Parameter playedGrace: How long just-played episodes linger in an
    ///   "unplayed"/"new" list before dropping out. Defaults to the standard
    ///   display grace so playlist detail views don't yank an episode the
    ///   instant it's marked played. Pass `nil` for a strict (no-grace)
    ///   resolution.
    func resolveEpisodes(
        for playlist: Playlist,
        maxLimit: Int? = nil,
        playedGrace: TimeInterval? = SmartPlaylistResolver.displayedPlayedGrace
    ) throws -> [Episode] {
        let interval = PerformanceLogger.shared.beginInterval(
            "PlaylistService.resolveEpisodes",
            metadata: "playlist=\(playlist.displayTitle), maxLimit=\(maxLimit.map(String.init) ?? "nil")"
        )
        var resultCount = 0
        defer {
            PerformanceLogger.shared.endInterval(interval, result: "count=\(resultCount)")
        }

        let playlist = try resolved(playlist)
        guard let definition = playlist.smartDefinition else { throw PlaylistServiceError.invalidSmartRules }
        let episodes = try SmartPlaylistResolver.resolve(
            definition,
            in: viewContext,
            maxLimit: maxLimit,
            playedGrace: playedGrace
        )
        resultCount = episodes.count
        return episodes
    }

    func seedDefaultSmartPlaylistsIfNeeded(defaults: UserDefaults = .standard) throws {
        guard defaults.integer(forKey: Self.defaultSmartPlaylistSeedVersionKey) < Self.defaultSmartPlaylistSeedVersion else {
            return
        }

        // Fetch existing system playlists by systemKey for in-place update.
        let existingPlaylists = try fetchPlaylists(sort: .recentlyUpdated)
        var systemPlaylists: [SmartPlaylistSystemKey: Playlist] = [:]
        for playlist in existingPlaylists {
            if let keyString = playlist.systemKey,
               let key = SmartPlaylistSystemKey(rawValue: keyString) {
                systemPlaylists[key] = playlist
            }
        }

        for key in SmartPlaylistSystemKey.allCases {
            let definition = key.definition
            if let existing = systemPlaylists[key] {
                // Update in place: replace rules JSON with the current definition,
                // preserving user-customized sort/limit (and title/syncToWatch which
                // live on the entity), plus — for the `onDeck` system key — the
                // migrated `showScope.podcastIDs`. Without that preserve, re-seeding
                // (e.g. a latch reset) would wipe migrated podcastIDs to [] (plan §4/§6).
                var preserved = definition
                if let existingDef = existing.smartDefinition {
                    preserved.sort = existingDef.sort
                    preserved.limit = existingDef.limit
                    if key == .onDeck {
                        preserved.preserveOnDeckPodcastIDs(from: existingDef)
                        // Upgrade an empty `selectedPodcastIDs` scope left by an
                        // earlier seed to `.allShows`, so existing installs whose
                        // On Deck never populated (no shows were ever selected)
                        // start showing every subscribed podcast. Non-empty
                        // selections are genuine user opt-ins and are left intact.
                        preserved.upgradeEmptyOnDeckScopeToAllShows()
                    }
                }
                existing.smartRulesJSON = try encodedRules(preserved)
                existing.updatedAt = Date()
                if key == .onDeck {
                    existing.syncToWatch = true
                }
            } else {
                var definition = definition
                if key == .onDeck {
                    // Fold pre-retirement `Podcast.includeInOnDeck == YES` opt-ins
                    // into the seeded playlist's `selectedPodcastIDs` rule. The
                    // attribute is still present in the schema during the
                    // transition phase (plan §4).
                    //
                    // When there are no legacy opt-ins to harvest (fresh installs,
                    // and upgrading users who had On Deck off for every show), seed
                    // the scope as `.allShows` so every subscribed podcast feeds On
                    // Deck automatically — otherwise an empty `selectedPodcastIDs`
                    // list matches no episodes and On Deck stays empty until the
                    // user manually edits the scope.
                    let harvested = harvestOnDeckPodcastIDs(in: viewContext)
                    definition = harvested.isEmpty
                        ? SmartPlaylistDefinition.onDeckAllShowsDefinition()
                        : SmartPlaylistDefinition.onDeckDefinition(podcastIDs: harvested)
                }
                let playlist = try createSmartPlaylist(
                    title: key.title,
                    definition: definition,
                    systemKey: key
                )
                if key == .onDeck {
                    playlist.syncToWatch = true
                }
            }
        }

        try save()
        defaults.set(Self.defaultSmartPlaylistSeedVersion, forKey: Self.defaultSmartPlaylistSeedVersionKey)
    }

    func rename(_ playlist: Playlist, title: String) throws {
        let playlist = try resolved(playlist)
        playlist.title = try normalizedTitle(title)
        playlist.updatedAt = Date()
        try save()
    }

    func delete(_ playlist: Playlist) throws {
        let playlist = try resolved(playlist)
        let wasWatchSynced = playlist.syncToWatch
        viewContext.delete(playlist)
        try save()
        if wasWatchSynced { notifyWatchOfPlaylistChange() }
    }

    @discardableResult
    func addEpisode(_ episode: Episode, to playlist: Playlist) throws -> PlaylistItem {
        let playlist = try resolved(playlist)
        guard !playlist.isSmartPlaylist else { throw PlaylistServiceError.smartPlaylistReadOnly }
        let episode = try resolved(episode)
        guard !playlist.orderedItems.contains(where: { $0.episode?.objectID == episode.objectID }) else {
            throw PlaylistServiceError.duplicateEpisode
        }

        let item = PlaylistItem(context: viewContext)
        item.id = UUID()
        item.addedAt = Date()
        item.sortOrder = nextSortOrder(for: playlist)
        item.playlist = playlist
        item.episode = episode
        playlist.updatedAt = Date()
        try validate(item)
        try save()
        if playlist.syncToWatch { notifyWatchOfPlaylistChange() }
        return item
    }

    /// Adds the given episodes to the playlist as individual episode items,
    /// preserving the order supplied by the caller. Episodes already present are
    /// skipped so a season can be re-added after new episodes arrive without
    /// creating duplicates. Saves once and notifies the watch once regardless of
    /// how many episodes are added. Returns the episode items that were newly
    /// added; an empty result means every episode was already present.
    @discardableResult
    func addEpisodes(_ episodes: [Episode], to playlist: Playlist) throws -> [PlaylistItem] {
        let playlist = try resolved(playlist)
        guard !playlist.isSmartPlaylist else { throw PlaylistServiceError.smartPlaylistReadOnly }
        let resolvedEpisodes = try episodes.map { try resolved($0) }

        let existingEpisodeIDs = Set(playlist.orderedItems.compactMap { $0.episode?.objectID })
        let episodesToAdd = resolvedEpisodes.filter { !existingEpisodeIDs.contains($0.objectID) }

        guard !episodesToAdd.isEmpty else { return [] }

        var nextOrder = nextSortOrder(for: playlist)
        var addedItems: [PlaylistItem] = []
        for episode in episodesToAdd {
            let item = PlaylistItem(context: viewContext)
            item.id = UUID()
            item.addedAt = Date()
            item.sortOrder = nextOrder
            item.playlist = playlist
            item.episode = episode
            try validate(item)
            addedItems.append(item)
            nextOrder += 1
        }
        playlist.updatedAt = Date()
        try save()
        if playlist.syncToWatch { notifyWatchOfPlaylistChange() }
        return addedItems
    }

    /// Adds every episode of the given show to the playlist as individual
    /// episode items, in playback order. Episodes already present are skipped so
    /// the show can be re-added after new episodes arrive without creating
    /// duplicates. Returns the episode items that were newly added.
    @discardableResult
    func addPodcast(_ podcast: Podcast, to playlist: Playlist) throws -> [PlaylistItem] {
        let playlist = try resolved(playlist)
        guard !playlist.isSmartPlaylist else { throw PlaylistServiceError.smartPlaylistReadOnly }
        let podcast = try resolved(podcast)

        let existingEpisodeIDs = Set(playlist.orderedItems.compactMap { $0.episode?.objectID })
        let allEpisodes = PodcastEpisodeOrdering.playbackOrderedEpisodes(for: podcast)
        let episodesToAdd = allEpisodes.filter { !existingEpisodeIDs.contains($0.objectID) }

        // A show with nothing to publish is not the same as a show already fully
        // added: the former can't be toggled off, so it needs its own message
        // rather than silently resolving to a no-op removal.
        guard !allEpisodes.isEmpty else {
            throw PlaylistServiceError.podcastHasNoEpisodes
        }

        guard !episodesToAdd.isEmpty else {
            throw PlaylistServiceError.duplicatePodcast
        }

        var nextOrder = nextSortOrder(for: playlist)
        var addedItems: [PlaylistItem] = []
        for episode in episodesToAdd {
            let item = PlaylistItem(context: viewContext)
            item.id = UUID()
            item.addedAt = Date()
            item.sortOrder = nextOrder
            item.playlist = playlist
            item.episode = episode
            try validate(item)
            addedItems.append(item)
            nextOrder += 1
        }
        playlist.updatedAt = Date()
        try save()
        if playlist.syncToWatch { notifyWatchOfPlaylistChange() }
        return addedItems
    }

    func remove(_ item: PlaylistItem) throws {
        let item = try resolved(item)
        let playlist = item.playlist
        let wasWatchSynced = playlist?.syncToWatch ?? false
        item.playlist = nil
        viewContext.delete(item)
        playlist?.updatedAt = Date()
        try save()
        if wasWatchSynced { notifyWatchOfPlaylistChange() }
    }

    func reorderItems(in playlist: Playlist, to orderedItems: [PlaylistItem]) throws {
        let playlist = try resolved(playlist)
        guard !playlist.isSmartPlaylist else { throw PlaylistServiceError.smartPlaylistReadOnly }
        let resolvedItems = try orderedItems.map { try resolved($0) }
        for (index, item) in resolvedItems.enumerated() {
            guard item.playlist?.objectID == playlist.objectID else { throw PlaylistServiceError.invalidItem }
            item.sortOrder = Int32(index)
        }
        playlist.updatedAt = Date()
        try save()
        if playlist.syncToWatch { notifyWatchOfPlaylistChange() }
    }

    func removeEpisode(_ episode: Episode, from playlist: Playlist) throws {
        let playlist = try resolved(playlist)
        if let item = playlist.orderedItems.first(where: { $0.episode?.objectID == episode.objectID }) {
            try remove(item)
        }
    }

    /// Removes every episode of the given show from the playlist. Mirrors
    /// `addPodcast`, which stores a show as its individual episodes.
    func removePodcast(_ podcast: Podcast, from playlist: Playlist) throws {
        let playlist = try resolved(playlist)
        let podcast = try resolved(podcast)
        let items = playlist.orderedItems.filter { $0.episode?.podcast?.objectID == podcast.objectID }
        guard !items.isEmpty else { return }

        let wasWatchSynced = playlist.syncToWatch
        for item in items {
            item.playlist = nil
            viewContext.delete(item)
        }
        playlist.updatedAt = Date()
        try save()
        if wasWatchSynced { notifyWatchOfPlaylistChange() }
    }

    func containsEpisode(_ episode: Episode, in playlist: Playlist) -> Bool {
        playlist.orderedItems.contains { $0.episode?.objectID == episode.objectID }
    }

    /// True when all of the show's episodes are present in the playlist. Used by
    /// the Add-to-Playlist toggle so re-adding a show whose feed has grown adds
    /// only the new episodes rather than reading as "already added".
    func containsPodcast(_ podcast: Podcast, in playlist: Playlist) -> Bool {
        let episodes = PodcastEpisodeOrdering.playbackOrderedEpisodes(for: podcast)
        guard !episodes.isEmpty else { return false }
        let presentEpisodeIDs = Set(playlist.orderedItems.compactMap { $0.episode?.objectID })
        return episodes.allSatisfy { presentEpisodeIDs.contains($0.objectID) }
    }

    func setSyncToWatch(_ enabled: Bool, for playlist: Playlist) throws {
        let playlist = try resolved(playlist)
        playlist.syncToWatch = enabled
        playlist.updatedAt = Date()
        try save()
        notifyWatchOfPlaylistChange()
    }

    static let expandWholeShowItemsKey = "com.audara.playlists.didExpandWholeShowItems"

    /// One-time migration: converts legacy "Whole show" playlist items (a single
    /// `.podcast` item) into individual episode items, expanded in playback order
    /// at the show item's original position. Shows are no longer stored as a
    /// collapsed unit, so existing playlists match the "add episodes
    /// individually" behavior new adds now use.
    func expandLegacyWholeShowItemsIfNeeded(defaults: UserDefaults = .standard) throws {
        guard !defaults.bool(forKey: Self.expandWholeShowItemsKey) else { return }

        let request: NSFetchRequest<PlaylistItem> = PlaylistItem.fetchRequest()
        request.predicate = NSPredicate(format: "podcast != nil AND episode == nil")
        let showItems = try viewContext.fetch(request)

        // Group the legacy show items by the playlist they belong to so each
        // playlist can be rebuilt in one pass with a clean, stable order.
        var showItemsByPlaylist: [NSManagedObjectID: [PlaylistItem]] = [:]
        for showItem in showItems {
            guard let playlist = showItem.playlist else {
                viewContext.delete(showItem)
                continue
            }
            showItemsByPlaylist[playlist.objectID, default: []].append(showItem)
        }

        var watchNeedsSync = false

        for (playlistID, itemsToExpand) in showItemsByPlaylist {
            guard let playlist = try? viewContext.existingObject(with: playlistID) as? Playlist else {
                itemsToExpand.forEach { viewContext.delete($0) }
                continue
            }

            let toExpand = Set(itemsToExpand.map(\.objectID))
            let addedAtByItem = Dictionary(
                uniqueKeysWithValues: itemsToExpand.map { ($0.objectID, $0.addedAt ?? Date()) }
            )
            var seenEpisodeIDs = Set(playlist.orderedItems.compactMap { $0.episode?.objectID })

            // Walk the playlist in its current order, replacing each show item
            // in place with its (not-yet-present) episodes as new episode items.
            var rebuilt: [PlaylistItem] = []
            for item in playlist.orderedItems {
                if toExpand.contains(item.objectID), let podcast = item.podcast {
                    let addedAt = addedAtByItem[item.objectID] ?? Date()
                    let episodes = PodcastEpisodeOrdering.playbackOrderedEpisodes(for: podcast)
                    for episode in episodes where !seenEpisodeIDs.contains(episode.objectID) {
                        seenEpisodeIDs.insert(episode.objectID)
                        let newItem = PlaylistItem(context: viewContext)
                        newItem.id = UUID()
                        newItem.addedAt = addedAt
                        newItem.playlist = playlist
                        newItem.episode = episode
                        rebuilt.append(newItem)
                    }
                    viewContext.delete(item)
                } else {
                    rebuilt.append(item)
                }
            }

            for (index, item) in rebuilt.enumerated() {
                item.sortOrder = Int32(index)
            }
            playlist.updatedAt = Date()
            if playlist.syncToWatch { watchNeedsSync = true }
        }

        if viewContext.hasChanges {
            try save()
            if watchNeedsSync { notifyWatchOfPlaylistChange() }
        }
        defaults.set(true, forKey: Self.expandWholeShowItemsKey)
    }

    func cleanupInvalidItems() throws {
        let playlists = try fetchPlaylists(sort: .recentlyUpdated)
        var changed = false
        for playlist in playlists {
            for item in playlist.orderedItems where item.resolvedKind == .invalid {
                viewContext.delete(item)
                playlist.updatedAt = Date()
                changed = true
            }
        }
        if changed {
            try save()
        }
    }

    private func sortDescriptors(for sort: PlaylistSortOption) -> [NSSortDescriptor] {
        switch sort {
        case .recentlyUpdated:
            return [
                NSSortDescriptor(key: "updatedAt", ascending: false),
                NSSortDescriptor(key: "title", ascending: true)
            ]
        case .title:
            return [
                NSSortDescriptor(key: "title", ascending: true),
                NSSortDescriptor(key: "updatedAt", ascending: false)
            ]
        case .created:
            return [
                NSSortDescriptor(key: "createdAt", ascending: false),
                NSSortDescriptor(key: "title", ascending: true)
            ]
        }
    }

    private func normalizedTitle(_ title: String) throws -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PlaylistServiceError.emptyTitle }
        return trimmed
    }

    private func encodedRules(_ definition: SmartPlaylistDefinition) throws -> String {
        let data = try JSONEncoder().encode(definition)
        guard let json = String(data: data, encoding: .utf8) else {
            throw PlaylistServiceError.invalidSmartRules
        }
        return json
    }

    private func nextSortOrder(for playlist: Playlist) -> Int32 {
        (playlist.orderedItems.map(\.sortOrder).max() ?? -1) + 1
    }

    private func validate(_ item: PlaylistItem) throws {
        guard item.resolvedKind != .invalid else { throw PlaylistServiceError.invalidItem }
    }

    private func resolved<T: NSManagedObject>(_ object: T) throws -> T {
        guard let resolved = try viewContext.existingObject(with: object.objectID) as? T else {
            throw PlaylistServiceError.missingObject
        }
        return resolved
    }

    private func save() throws {
        if viewContext.hasChanges {
            try viewContext.save()
        }
    }

    private func notifyWatchOfPlaylistChange() {
        let watchManager = WatchConnectivityManager.shared
        watchManager.invalidatePlaylistsCache()
        watchManager.sendAuthoritativeLibraryList()
        WatchSyncCoordinator.shared.recomputePlaylistSyncEligibility()
        // Pull down any not-yet-downloaded episodes now covered by a "Sync to Watch"
        // playlist so they can transfer (a transfer needs a local file). Gated by the
        // "Auto-cache episodes" preference inside reconcileProtectedReadinessDownloads.
        PodcastDownloadManager.shared.reconcileProtectedReadinessDownloads(reason: "playlist-change")
    }

    private func notifySmartPlaylistRulesChanged() {
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.ruleChange)
    }
}

// MARK: - Errors

enum PodcastServiceError: LocalizedError {
    case alreadySubscribed
    case invalidFeedURL
    case feedParseFailure(Error)
    case networkError(Error)
    case podcastNotFound

    var errorDescription: String? {
        switch self {
        case .alreadySubscribed:
            return "You are already subscribed to this podcast"
        case .invalidFeedURL:
            return "The feed URL is invalid or malformed"
        case .feedParseFailure(let error):
            return "Failed to parse podcast feed: \(error.localizedDescription)"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .podcastNotFound:
            return "Podcast not found"
        }
    }
}

// MARK: - OPML Import Result

/// Result of OPML import operation
struct OPMLImportResult {
    let totalFeeds: Int
    let imported: Int
    let skipped: Int
    let failed: Int
    let errors: [String]

    var successRate: Double {
        guard totalFeeds > 0 else { return 0 }
        return Double(imported) / Double(totalFeeds)
    }

    var summary: String {
        "\(imported) imported, \(skipped) already subscribed, \(failed) failed"
    }
}

struct RefreshSummary {
    let successfulFeeds: Int
    let failedFeeds: Int
    let totalNewEpisodes: Int

    var wasSuccessful: Bool {
        failedFeeds == 0
    }
}

enum RefreshTrigger: String {
    case startupLowPriority
    case uiIdle
    case manualPull
    case backgroundResume
    case backgroundRefresh = "background-refresh"

    var bypassesStalenessGate: Bool {
        self == .manualPull || self == .backgroundRefresh
    }

    var bypassesCooldown: Bool {
        self == .manualPull
    }
}

actor RefreshCoordinator {
    static let shared = RefreshCoordinator()

    private let startupStalenessWindow: TimeInterval = 30 * 60
    private let cooldownWindow: TimeInterval = 20

    private var activeToken: UUID?
    private var activeTrigger: RefreshTrigger?
    private var lastCompletedAt: Date?
    private var lastSuccessfulAt: Date?
    private let refreshLog = Logger(subsystem: "com.audara.app", category: "refresh")

    private init() {}

    #if DEBUG
    func resetForTesting() {
        activeToken = nil
        activeTrigger = nil
        lastCompletedAt = nil
        lastSuccessfulAt = nil
    }
    #endif

    func canRunStartupRefresh(lastSuccess: Date?) -> Bool {
        isStale(lastSuccess ?? lastSuccessfulAt)
    }

    func startRefreshIfAllowed(
        trigger: RefreshTrigger,
        force: Bool = false,
        lastSuccess: Date?
    ) -> UUID? {
        if activeToken != nil {
            refreshLog.debug("refresh.skip reason=inflight trigger=\(trigger.rawValue, privacy: .public)")
            return nil
        }

        let now = Date()
        if !force, !trigger.bypassesCooldown, let lastCompletedAt,
           now.timeIntervalSince(lastCompletedAt) < cooldownWindow {
            refreshLog.debug("refresh.skip reason=cooldown trigger=\(trigger.rawValue, privacy: .public)")
            return nil
        }

        if !force, !trigger.bypassesStalenessGate,
           !isStale(lastSuccess ?? lastSuccessfulAt) {
            refreshLog.debug("refresh.skip reason=fresh-enough trigger=\(trigger.rawValue, privacy: .public)")
            return nil
        }

        let token = UUID()
        activeToken = token
        activeTrigger = trigger
        refreshLog.info("refresh.start trigger=\(trigger.rawValue, privacy: .public)")
        return token
    }

    func finishRefresh(_ token: UUID, success: Bool, completedAt: Date = Date()) {
        guard activeToken == token else { return }
        activeToken = nil
        activeTrigger = nil
        lastCompletedAt = completedAt
        if success {
            lastSuccessfulAt = completedAt
        }
        refreshLog.info("refresh.finish success=\(success, privacy: .public)")
    }

    private func isStale(_ lastSuccess: Date?) -> Bool {
        guard let lastSuccess else { return true }
        return Date().timeIntervalSince(lastSuccess) >= startupStalenessWindow
    }
}

private struct RefreshEntry {
    let objectID: NSManagedObjectID
    let title: String
}
