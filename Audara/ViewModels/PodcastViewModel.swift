//
//  PodcastViewModel.swift
//  Audara
//
//  Created on 2025-12-29.
//  TASK-301: PodcastViewModel Implementation
//
//  ViewModel for podcast list and episode management UI
//

import Foundation
import SwiftUI
import Combine
import CoreData
import os

enum PodcastSortOption: String, CaseIterable {
    case title = "Title"
    case recentlyUpdated = "Recently Updated"
    case newEpisodes = "New Episodes"
    case recentlyPlayed = "Recently Played"
}

/// ViewModel for podcast subscription and episode management
@MainActor
class PodcastViewModel: ObservableObject {

    // MARK: - Published Properties

    @Published var podcasts: [Podcast] = []
    @Published var sortOption: PodcastSortOption = .title
    @Published var selectedPodcast: Podcast?
    @Published var episodes: [Episode] = []
    @Published var sortedPodcasts: [Podcast] = []
    @Published var newEpisodeCounts: [UUID: Int] = [:]
    @Published var subscriptionSearchEpisodes: [Episode] = []
    @Published var isSearchingSubscriptionEpisodes = false
    @Published var podcastSearchEpisodes: [Episode] = []
    @Published var isSearchingPodcastEpisodes = false
    @Published var playlistContentSearchResults = PlaylistContentSearchResults.empty
    @Published var isSearchingPlaylistContent = false

    @Published var isRefreshing = false
    @Published var showAddFeedSheet = false
    @Published var startOPMLImport = false
    @Published var feedURL: String = ""
    @Published var errorMessage: String?
    @Published var showError = false

    // MARK: - Pagination State

    static let pageSize = 50
    @Published var totalEpisodeCount: Int = 0
    @Published var isLoadingMoreEpisodes = false
    var hasMoreEpisodes: Bool { episodes.count < totalEpisodeCount }

    // MARK: - Dependencies

    private(set) var podcastService: PodcastService
    private var cancellables = Set<AnyCancellable>()
    private var scheduledSubscriptionSearchTask: Task<Void, Never>?
    private var scheduledPlaylistContentSearchTask: Task<Void, Never>?
    private var scheduledPodcastSearchTask: Task<Void, Never>?
    private var pendingSubscriptionSearchQuery = ""
    private var pendingPodcastSearchQuery = ""
    private var pendingPlaylistContentSearchQuery = ""

    private var listSnapshotTask: Task<Void, Never>?
    private var listSnapshotGeneration = 0
    private var lastPlayedDates: [NSManagedObjectID: Date] = [:]

    // MARK: - Initialization

    init(podcastService: PodcastService? = nil) {
        self.podcastService = podcastService ?? PodcastService()

        // Subscribe to service updates
        self.podcastService.$podcasts
            .assign(to: &$podcasts)

        self.podcastService.$isRefreshing
            .assign(to: &$isRefreshing)

        // Recompute sorted list and episode counts whenever podcasts or sort option change
        Publishers.CombineLatest($podcasts, $sortOption)
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] podcasts, sortOption in
                guard let self else { return }
                self.scheduleListSnapshot(podcasts: podcasts, sortOption: sortOption)
            }
            .store(in: &cancellables)
    }

    // MARK: - Public Methods

    /// Load all podcasts
    private var hasLoadedPodcasts = false
    private var hasScheduledStartupRefresh = false

    func loadPodcasts() {
        let interval = PerformanceLogger.shared.beginInterval("PodcastViewModel.loadPodcasts")
        podcastService.loadPodcasts()
        hasLoadedPodcasts = true
        PerformanceLogger.shared.endInterval(interval, result: "count=\(podcastService.podcasts.count)")
    }

    /// Load podcasts only on first call; subsequent calls are no-ops.
    /// Use `loadPodcasts()` directly for explicit refresh (e.g. pull-to-refresh).
    func loadPodcastsIfNeeded() {
        guard !hasLoadedPodcasts else { return }
        loadPodcasts()
    }

    func scheduleStartupRefreshesIfNeeded() {
        guard !hasScheduledStartupRefresh else { return }
        hasScheduledStartupRefresh = true

        podcastService.scheduleArtworkBackfillIfNeeded()

        Task(priority: .background) { [weak self] in
            await self?.requestRefresh(trigger: .startupLowPriority)
        }

        Task(priority: .background) { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            await self?.requestRefresh(trigger: .uiIdle)
        }
    }

    // Backward-compatible entry point for existing callers.
    func refreshOnStartupIfNeeded() {
        scheduleStartupRefreshesIfNeeded()
    }

    /// Subscribe to a new podcast
    func subscribeToPodcast() async {
        let trimmed = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty else {
            showErrorMessage("Please enter a feed URL")
            return
        }

        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else {
            showErrorMessage("Please enter a valid http or https feed URL")
            return
        }

        feedURL = trimmed

        do {
            let podcast = try await podcastService.subscribe(to: feedURL)
            #if DEBUG
            print("✅ Subscribed to: \(podcast.title ?? "Unknown")")
            #endif

            // Clear input and close sheet
            feedURL = ""
            showAddFeedSheet = false

            // Select the new podcast
            selectedPodcast = podcast
            loadEpisodes(for: podcast)
        } catch PodcastServiceError.alreadySubscribed {
            showErrorMessage("You are already subscribed to this podcast")
        } catch {
            showErrorMessage(Self.friendlyErrorMessage(for: error))
        }
    }

    /// Unsubscribe from a podcast
    func unsubscribe(from podcast: Podcast) {
        do {
            try podcastService.unsubscribe(from: podcast)

            // Clear selection if this was the selected podcast
            if selectedPodcast?.id == podcast.id {
                selectedPodcast = nil
                episodes = []
            }
        } catch {
            showErrorMessage("Failed to unsubscribe: \(error.localizedDescription)")
        }
    }

    /// Load episodes for a specific podcast (first page only)
    func loadEpisodes(for podcast: Podcast) {
        let interval = PerformanceLogger.shared.beginInterval("PodcastViewModel.loadEpisodes")
        defer { PerformanceLogger.shared.endInterval(interval, result: "count=\(episodes.count)") }
        selectedPodcast = podcast
        totalEpisodeCount = podcastService.totalEpisodeCount(for: podcast)
        episodes = podcastService.getEpisodes(for: podcast, limit: Self.pageSize, offset: 0)
        #if DEBUG
        print("📚 Loaded \(episodes.count)/\(totalEpisodeCount) episodes for: \(podcast.title ?? "Unknown")")
        #endif
    }

    /// Load the next page of episodes if the user is near the end of the list.
    /// Thread-safe: coalesces rapid calls via `isLoadingMoreEpisodes` guard.
    func loadMoreEpisodesIfNeeded(currentIndex: Int) {
        guard currentIndex >= episodes.count - 10 else { return }
        guard episodes.count < totalEpisodeCount else { return }
        guard !isLoadingMoreEpisodes else { return }
        guard let podcast = selectedPodcast else { return }

        isLoadingMoreEpisodes = true

        let offset = episodes.count
        let nextBatch = podcastService.getEpisodes(
            for: podcast,
            limit: Self.pageSize,
            offset: offset
        )

        episodes.append(contentsOf: nextBatch)
        isLoadingMoreEpisodes = false
        #if DEBUG
        print("📚 Loaded more episodes: \(episodes.count)/\(totalEpisodeCount) for: \(podcast.title ?? "Unknown")")
        #endif
    }

    /// Mark episode as played
    func markAsPlayed(_ episode: Episode) {
        do {
            try podcastService.markAsPlayed(episode)
            refreshEpisodesIfNeeded()
        } catch {
            showErrorMessage("Failed to mark as played: \(error.localizedDescription)")
        }
    }

    /// Mark episode as unplayed
    func markAsUnplayed(_ episode: Episode) {
        do {
            try podcastService.markAsUnplayed(episode)
            refreshEpisodesIfNeeded()
        } catch {
            showErrorMessage("Failed to mark as unplayed: \(error.localizedDescription)")
        }
    }

    /// Mark all episodes as played for a podcast
    func markAllAsPlayed(for podcast: Podcast) {
        do {
            try podcastService.markAllAsPlayed(for: podcast)
            refreshEpisodesIfNeeded()
        } catch {
            showErrorMessage("Failed to mark all as played: \(error.localizedDescription)")
        }
    }

    /// Toggle favorite status
    func toggleFavorite(_ episode: Episode) {
        do {
            try podcastService.toggleFavorite(episode)
            refreshEpisodesIfNeeded()
        } catch {
            showErrorMessage("Failed to toggle favorite: \(error.localizedDescription)")
        }
    }

    /// Toggle favorite status for a podcast/show.
    func toggleFavoriteShow(_ podcast: Podcast) {
        do {
            try podcastService.toggleFavoriteShow(podcast)
            loadPodcasts()
        } catch {
            showErrorMessage("Failed to toggle favorite show: \(error.localizedDescription)")
        }
    }

    /// Get new episode count for a podcast (cached O(1) lookup)
    func newEpisodeCount(for podcast: Podcast) -> Int {
        newEpisodeCounts[podcast.id ?? UUID()] ?? 0
    }

    /// Get latest episode title for a podcast
    func latestEpisodeTitle(for podcast: Podcast) -> String? {
        guard let episodes = podcast.episodes as? Set<Episode>,
              !episodes.isEmpty else {
            return nil
        }

        let latest = episodes.max { lhs, rhs in
            let leftDate = lhs.pubDate ?? Date.distantPast
            let rightDate = rhs.pubDate ?? Date.distantPast
            return leftDate < rightDate
        }

        return latest?.title
    }

    /// Check if clipboard contains a valid feed URL
    func checkClipboard() {
        #if !os(watchOS)
        if let clipboardString = UIPasteboard.general.string {
            // Check if it looks like a feed URL
            if clipboardString.hasPrefix("http") &&
               (clipboardString.contains("rss") ||
                clipboardString.contains("feed") ||
                clipboardString.contains("xml") ||
                clipboardString.hasSuffix(".rss") ||
                clipboardString.hasSuffix(".xml")) {
                feedURL = clipboardString
                #if DEBUG
                print("📋 Detected feed URL in clipboard")
                #endif
            }
        }
        #endif
    }

    /// Import podcasts from OPML file
    /// - Parameter opmlData: The OPML file data
    func importOPML(_ opmlData: Data) async {
        do {
            let result = try await podcastService.importFromOPML(opmlData)

            // Show success message
            if result.imported > 0 {
                let message = "Successfully imported \(result.imported) podcast\(result.imported == 1 ? "" : "s")"
                #if DEBUG
                print("✅ \(message)")
                #endif

                // Show detailed summary if there were skips or failures
                if result.skipped > 0 || result.failed > 0 {
                    let details = result.summary
                    showErrorMessage("Import complete: \(details)")
                }

                // Close sheet on success
                showAddFeedSheet = false
            } else {
                // All were either skipped or failed
                if result.skipped > 0 && result.failed == 0 {
                    showErrorMessage("All podcasts from the OPML file are already in your library")
                } else {
                    showErrorMessage("Failed to import any podcasts: \(result.summary)")
                }
            }
        } catch {
            showErrorMessage("Failed to import OPML file: \(error.localizedDescription)")
        }
    }

    /// Import podcasts from parsed OPML feeds
    /// - Parameter feeds: Parsed OPML feeds
    /// - Returns: Import result if successful
    func importOPMLFeeds(_ feeds: [OPMLFeed]) async -> OPMLImportResult? {
        do {
            let result = try await podcastService.importFeeds(feeds)

            // Show success message
            if result.imported > 0 {
                let message = "Successfully imported \(result.imported) podcast\(result.imported == 1 ? "" : "s")"
                #if DEBUG
                print("✅ \(message)")
                #endif

                // Show detailed summary if there were skips or failures
                if result.skipped > 0 || result.failed > 0 {
                    let details = result.summary
                    showErrorMessage("Import complete: \(details)")
                }
            } else {
                // All were either skipped or failed
                if result.skipped > 0 && result.failed == 0 {
                    showErrorMessage("All selected podcasts are already in your library")
                } else {
                    showErrorMessage("Failed to import any podcasts: \(result.summary)")
                }
            }

            return result
        } catch {
            showErrorMessage("Failed to import OPML feeds: \(error.localizedDescription)")
            return nil
        }
    }

    /// Refresh a single podcast's feed
    /// - Parameter podcast: The podcast to refresh
    func refreshPodcast(_ podcast: Podcast, trigger: AutoDownloadTrigger = .manual) async {
        do {
            let result = try await podcastService.refreshPodcast(
                podcast,
                autoDownload: shouldAutoDownload,
                trigger: trigger
            )
            #if DEBUG
            print("✅ Refreshed: \(result.summary)")
            #endif

            // Refresh episodes if this is the currently selected podcast
            if selectedPodcast?.id == podcast.id {
                loadEpisodes(for: podcast)
            }

            rebuildNewEpisodeCounts()
        } catch {
            showErrorMessage("Failed to refresh podcast: \(error.localizedDescription)")
        }
    }

    /// Refresh all subscribed podcasts
    func refreshAll(trigger: AutoDownloadTrigger = .manual) async {
        await requestRefresh(trigger: .manualPull, force: true, autoDownloadTrigger: trigger)
    }

    func requestRefresh(
        trigger: RefreshTrigger,
        force: Bool = false,
        autoDownloadTrigger: AutoDownloadTrigger? = nil
    ) async {
        let token = await RefreshCoordinator.shared.startRefreshIfAllowed(
            trigger: trigger,
            force: force,
            lastSuccess: podcastService.lastSuccessfulFullRefresh
        )
        guard let token else { return }

        let resolvedAutoTrigger = autoDownloadTrigger ?? defaultAutoDownloadTrigger(for: trigger)
        let summary = await podcastService.refreshAll(
            autoDownload: shouldAutoDownload,
            trigger: resolvedAutoTrigger
        )
        await RefreshCoordinator.shared.finishRefresh(token, success: summary.wasSuccessful)

        // Refresh episodes if we have a selected podcast
        if let podcast = selectedPodcast {
            loadEpisodes(for: podcast)
        }

        rebuildNewEpisodeCounts()

        // Pull-to-refresh also reconciles play state with a linked PinePods account.
        if trigger == .manualPull, PinePodsAccountStore.shared.isConnected {
            PinePodsSyncBridge.shared.foregroundSync(force: true)
        }
    }

    func setAutoDownload(_ enabled: Bool, for podcast: Podcast) {
        do {
            try podcastService.setAutoDownload(enabled, for: podcast)
            loadPodcasts()
        } catch {
            showErrorMessage("Failed to update auto-download: \(error.localizedDescription)")
        }
    }

    func scheduleSubscriptionEpisodeSearch(for query: String, debounce: TimeInterval = 0.25) {
        scheduledSubscriptionSearchTask?.cancel()

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let didChangeQuery = pendingSubscriptionSearchQuery != trimmedQuery
        pendingSubscriptionSearchQuery = trimmedQuery

        guard !trimmedQuery.isEmpty else {
            subscriptionSearchEpisodes = []
            isSearchingSubscriptionEpisodes = false
            return
        }

        if didChangeQuery {
            subscriptionSearchEpisodes = []
        }
        isSearchingSubscriptionEpisodes = true
        scheduledSubscriptionSearchTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(debounce, 0) * 1_000_000_000)
            if nanos > 0 {
                try? await Task.sleep(nanoseconds: nanos)
            }
            guard !Task.isCancelled else { return }
            self?.performSubscriptionEpisodeSearch(query: trimmedQuery)
        }
    }

    /// Search a single podcast's full catalog. The detail list only holds the
    /// pages scrolled so far, so filtering it in memory would silently miss
    /// older episodes — this queries the database instead.
    func schedulePodcastEpisodeSearch(
        for query: String,
        in podcast: Podcast,
        debounce: TimeInterval = 0.25
    ) {
        scheduledPodcastSearchTask?.cancel()

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let didChangeQuery = pendingPodcastSearchQuery != trimmedQuery
        pendingPodcastSearchQuery = trimmedQuery

        guard !trimmedQuery.isEmpty else {
            podcastSearchEpisodes = []
            isSearchingPodcastEpisodes = false
            return
        }

        if didChangeQuery {
            podcastSearchEpisodes = []
        }
        isSearchingPodcastEpisodes = true
        scheduledPodcastSearchTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(debounce, 0) * 1_000_000_000)
            if nanos > 0 {
                try? await Task.sleep(nanoseconds: nanos)
            }
            guard !Task.isCancelled else { return }
            self?.performPodcastEpisodeSearch(query: trimmedQuery, podcast: podcast)
        }
    }

    /// Clear per-podcast search state when leaving the detail screen or when
    /// the search field is dismissed.
    func clearPodcastEpisodeSearch() {
        scheduledPodcastSearchTask?.cancel()
        scheduledPodcastSearchTask = nil
        pendingPodcastSearchQuery = ""
        podcastSearchEpisodes = []
        isSearchingPodcastEpisodes = false
    }

    func schedulePlaylistContentSearch(for query: String, debounce: TimeInterval = 0.25) {
        scheduledPlaylistContentSearchTask?.cancel()

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let didChangeQuery = pendingPlaylistContentSearchQuery != trimmedQuery
        pendingPlaylistContentSearchQuery = trimmedQuery

        guard !trimmedQuery.isEmpty else {
            playlistContentSearchResults = .empty
            isSearchingPlaylistContent = false
            return
        }

        if didChangeQuery {
            playlistContentSearchResults = .empty
        }
        isSearchingPlaylistContent = true
        scheduledPlaylistContentSearchTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(debounce, 0) * 1_000_000_000)
            if nanos > 0 {
                try? await Task.sleep(nanoseconds: nanos)
            }
            guard !Task.isCancelled else { return }
            self?.performPlaylistContentSearch(query: trimmedQuery)
        }
    }

    /// Get the last played episode date for a podcast (for "Recently Played" sort)
    static func lastPlayedEpisodeDate(for podcast: Podcast) -> Date {
        guard let episodes = podcast.episodes?.allObjects as? [Episode] else {
            return .distantPast
        }
        return episodes.compactMap { $0.playedDate }.max() ?? .distantPast
    }

    /// Format a relative time string (e.g. "2h ago", "3d ago")
    func lastPlayedLabel(for podcast: Podcast) -> String? {
        let date = lastPlayedDates[podcast.objectID] ?? .distantPast
        guard date != .distantPast else { return nil }

        let interval = Date().timeIntervalSince(date)
        if interval < 3600 {
            return "Last played: \(Int(interval / 60))m ago"
        } else if interval < 86400 {
            return "Last played: \(Int(interval / 3600))h ago"
        } else {
            return "Last played: \(Int(interval / 86400))d ago"
        }
    }

    // MARK: - Private Methods

    private var shouldAutoDownload: Bool {
        UserDefaults.standard.bool(forKey: "autoDownloadNewEpisodes")
    }

    private func defaultAutoDownloadTrigger(for trigger: RefreshTrigger) -> AutoDownloadTrigger {
        switch trigger {
        case .startupLowPriority, .uiIdle, .backgroundResume, .backgroundRefresh:
            return .startup
        case .manualPull:
            return .manual
        }
    }

    private func performSubscriptionEpisodeSearch(query: String) {
        guard pendingSubscriptionSearchQuery == query else { return }
        let interval = PerformanceLogger.shared.beginInterval(
            "PodcastViewModel.performSubscriptionEpisodeSearch",
            metadata: "queryLength=\(query.count)"
        )
        var resultCount = 0
        defer {
            PerformanceLogger.shared.endInterval(interval, result: "results=\(resultCount)")
        }

        do {
            subscriptionSearchEpisodes = try podcastService.searchSubscribedEpisodes(matchingTitle: query)
            resultCount = subscriptionSearchEpisodes.count
        } catch {
            #if DEBUG
            print("❌ Failed to search podcast episodes: \(error.localizedDescription)")
            #endif
            subscriptionSearchEpisodes = []
        }

        if pendingSubscriptionSearchQuery == query {
            isSearchingSubscriptionEpisodes = false
        }
    }

    private func performPodcastEpisodeSearch(query: String, podcast: Podcast) {
        guard pendingPodcastSearchQuery == query else { return }
        let interval = PerformanceLogger.shared.beginInterval(
            "PodcastViewModel.performPodcastEpisodeSearch",
            metadata: "queryLength=\(query.count)"
        )
        var resultCount = 0
        defer {
            PerformanceLogger.shared.endInterval(interval, result: "results=\(resultCount)")
        }

        podcastSearchEpisodes = podcastService.searchEpisodes(for: podcast, matching: query)
        resultCount = podcastSearchEpisodes.count

        if pendingPodcastSearchQuery == query {
            isSearchingPodcastEpisodes = false
        }
    }

    private func performPlaylistContentSearch(query: String) {
        guard pendingPlaylistContentSearchQuery == query else { return }
        let interval = PerformanceLogger.shared.beginInterval(
            "PodcastViewModel.performPlaylistContentSearch",
            metadata: "queryLength=\(query.count)"
        )
        var podcastCount = 0
        var episodeCount = 0
        defer {
            PerformanceLogger.shared.endInterval(
                interval,
                result: "podcasts=\(podcastCount), episodes=\(episodeCount)"
            )
        }

        do {
            playlistContentSearchResults = try podcastService.searchPlaylistContent(matching: query)
            podcastCount = playlistContentSearchResults.podcasts.count
            episodeCount = playlistContentSearchResults.episodes.count
        } catch {
            #if DEBUG
            print("❌ Failed to search playlist content: \(error.localizedDescription)")
            #endif
            playlistContentSearchResults = .empty
        }

        if pendingPlaylistContentSearchQuery == query {
            isSearchingPlaylistContent = false
        }
    }

    private func refreshEpisodesIfNeeded() {
        // Refresh episodes list if we have a selected podcast
        if let podcast = selectedPodcast {
            totalEpisodeCount = podcastService.totalEpisodeCount(for: podcast)
            episodes = podcastService.getEpisodes(for: podcast, limit: max(episodes.count, Self.pageSize), offset: 0)
        }
        // Rebuild cached counts so sortedPodcasts updates
        rebuildNewEpisodeCounts()
    }

    func refreshListSummary() async {
        scheduleListSnapshot(podcasts: podcasts, sortOption: sortOption)
        await listSnapshotTask?.value
    }

    private func rebuildNewEpisodeCounts() {
        scheduleListSnapshot(podcasts: podcasts, sortOption: sortOption)
    }

    private func scheduleListSnapshot(podcasts: [Podcast], sortOption: PodcastSortOption) {
        listSnapshotTask?.cancel()
        listSnapshotGeneration += 1
        let generation = listSnapshotGeneration
        let objectIDs = podcasts.map(\.objectID).filter { !$0.isTemporaryID }
        // Show the list immediately without touching episode relationships.
        sortedPodcasts = Self.sortPodcasts(podcasts, by: sortOption, counts: newEpisodeCounts, playedDates: lastPlayedDates)
        listSnapshotTask = Task { [weak self] in
            guard let self else { return }
            do {
                let snapshot = try await podcastService.listSnapshot(podcastIDs: objectIDs)
                guard !Task.isCancelled, generation == listSnapshotGeneration,
                      self.podcasts.map(\.objectID).filter({ !$0.isTemporaryID }) == objectIDs else { return }
                newEpisodeCounts = snapshot.newEpisodeCounts
                lastPlayedDates = snapshot.lastPlayedDates
                sortedPodcasts = Self.sortPodcasts(self.podcasts, by: self.sortOption,
                                                  counts: newEpisodeCounts, playedDates: lastPlayedDates)
            } catch {
                guard !Task.isCancelled, generation == listSnapshotGeneration else { return }
                // Retain the visible snapshot on failure rather than clearing the list.
                Logger(subsystem: "com.audara.app", category: "podcastSummary").error("Podcast list summary failed: \(error.localizedDescription)")
            }
        }
    }

    private static func sortPodcasts(_ podcasts: [Podcast], by sortOption: PodcastSortOption, counts: [UUID: Int], playedDates: [NSManagedObjectID: Date]) -> [Podcast] {
        let interval = PerformanceLogger.shared.beginInterval(
            "PodcastViewModel.sortPodcasts",
            metadata: "podcasts=\(podcasts.count), sort=\(sortOption.rawValue)"
        )
        let playedEpisodeVisits = 0
        defer {
            PerformanceLogger.shared.endInterval(
                interval,
                result: "sorted=\(podcasts.count), playedEpisodeVisits=\(playedEpisodeVisits)"
            )
        }

        switch sortOption {
        case .title:
            return podcasts.sorted {
                ($0.title ?? "").localizedCaseInsensitiveCompare($1.title ?? "") == .orderedAscending
            }
        case .recentlyUpdated:
            return podcasts.sorted {
                ($0.lastRefresh ?? .distantPast) > ($1.lastRefresh ?? .distantPast)
            }
        case .newEpisodes:
            return podcasts.sorted {
                (counts[$0.id ?? UUID()] ?? 0) > (counts[$1.id ?? UUID()] ?? 0)
            }
        case .recentlyPlayed:
            return podcasts.sorted { a, b in
                let aDate = playedDates[a.objectID] ?? .distantPast
                let bDate = playedDates[b.objectID] ?? .distantPast
                return aDate > bDate
            }
        }
    }

    private func showErrorMessage(_ message: String) {
        errorMessage = message
        showError = true
        #if DEBUG
        print("❌ Error: \(message)")
        #endif
    }

    private static func friendlyErrorMessage(for error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed:
                return "Couldn't reach that feed. Check your connection and try again."
            case NSURLErrorBadURL, NSURLErrorUnsupportedURL:
                return "That doesn't look like a valid podcast URL."
            default:
                return "A network error occurred. Please try again."
            }
        }
        if nsError.domain == "XMLParser" || nsError.localizedDescription.lowercased().contains("parse") {
            return "We couldn't read that feed. It may not be a valid podcast."
        }
        return "Failed to subscribe: \(error.localizedDescription)"
    }
}

// MARK: - Playlist View Model

enum PlaylistAddSource: Identifiable {
    case episode(Episode)
    case podcast(Podcast)
    /// A season of a serial show: its episodes plus a display title for the
    /// add-to-playlist sheet (e.g. "Dateline NBC — Season 2").
    case season(title: String, episodes: [Episode])

    var id: String {
        switch self {
        case .episode(let episode):
            return "episode-\(episode.objectID.uriRepresentation().absoluteString)"
        case .podcast(let podcast):
            return "podcast-\(podcast.objectID.uriRepresentation().absoluteString)"
        case .season(let title, let episodes):
            let episodeIDs = episodes
                .map { $0.objectID.uriRepresentation().absoluteString }
                .joined(separator: ",")
            return "season-\(title)-\(episodeIDs)"
        }
    }

    var title: String {
        switch self {
        case .episode(let episode):
            return episode.title ?? "Episode"
        case .podcast(let podcast):
            return podcast.title ?? "Show"
        case .season(let title, _):
            return title
        }
    }
}

struct PlaylistAddItemsTarget: Identifiable {
    let playlist: Playlist

    var id: NSManagedObjectID {
        playlist.objectID
    }
}

final class PlaylistSaveClassifier: @unchecked Sendable {
    private let lock = NSLock()
    private let pending = NSMapTable<NSManagedObjectContext, NSNumber>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    static func relevant(_ object: NSManagedObject, keys: Set<String>) -> Bool {
        let entity = object.entity.name ?? ""
        guard ["Playlist", "PlaylistItem", "Episode", "Podcast", "EpisodeWatchSyncState"].contains(entity) else { return false }
        // Playlist.updatedAt determines the Recently Updated order; a sync tick's timestamp does not.
        let ignored: Set<String> = entity == "EpisodeWatchSyncState" ? ["updatedAt", "progress"] : ["currentTime", "lastPlaybackPosition"]
        return !keys.isEmpty && !keys.isSubset(of: ignored)
    }

    func willSave(_ context: NSManagedObjectContext) {
        let structural = context.insertedObjects.union(context.deletedObjects).contains {
            ["Playlist", "PlaylistItem", "Episode", "Podcast", "EpisodeWatchSyncState"].contains($0.entity.name ?? "")
        }
        let changed = structural || context.updatedObjects.contains { Self.relevant($0, keys: Set($0.changedValues().keys)) }
        lock.withLock {
            let previous = pending.object(forKey: context)?.boolValue ?? false
            pending.setObject(NSNumber(value: previous || changed), forKey: context)
        }
    }

    func didSave(_ context: NSManagedObjectContext) -> Bool {
        lock.withLock {
            let changed = pending.object(forKey: context)?.boolValue ?? true // observer attached mid-save
            pending.removeObject(forKey: context)
            return changed
        }
    }
}

struct PlaylistRowSnapshot {
    let itemCount: Int
    let knownDuration: TimeInterval?
    let artworkPodcastIDs: [NSManagedObjectID]
    let watchSyncProgress: PlaylistWatchSyncProgress

    static func build(for playlist: Playlist) -> Self {
        Self(itemCount: playlist.itemCount, knownDuration: playlist.knownDuration,
             artworkPodcastIDs: playlist.artworkPodcasts.map(\.objectID),
             watchSyncProgress: playlist.watchSyncProgress)
    }
}

/// Everything the playlist detail screen needs, as IDs and scalars, so it can be built on a
/// background context once per change instead of being recomputed on every `body` pass.
struct PlaylistDetailSnapshot: Sendable {
    struct Item: Sendable {
        let id: NSManagedObjectID
        let duration: TimeInterval?
    }

    let playlistID: NSManagedObjectID
    let itemCount: Int
    let knownDuration: TimeInterval?
    let hasContent: Bool
    /// Manual playlists: every item in display order, with its duration already worked out.
    let items: [Item]
    /// Smart playlists: the resolved episodes in display order (with the played-grace window).
    let episodeIDs: [NSManagedObjectID]
    let artworkPodcastIDs: [NSManagedObjectID]

    /// Must run on the queue of `playlist`'s context.
    static func build(for playlist: Playlist) -> Self {
        let artwork = playlist.artworkPodcasts.map(\.objectID)
        guard playlist.isSmartPlaylist else {
            let ordered = playlist.orderedItems
            let items = ordered.map { Item(id: $0.objectID, duration: $0.knownDuration) }
            var total: TimeInterval = 0
            var known = true
            for item in items {
                guard let duration = item.duration else { known = false; break }
                total += duration
            }
            return Self(
                playlistID: playlist.objectID,
                itemCount: items.count,
                knownDuration: known ? total : nil,
                hasContent: ordered.contains { $0.resolvedKind != .invalid },
                items: items,
                episodeIDs: [],
                artworkPodcastIDs: artwork
            )
        }
        var episodeIDs: [NSManagedObjectID] = []
        if let definition = playlist.smartDefinition, let context = playlist.managedObjectContext {
            let episodes = (try? SmartPlaylistResolver.resolve(
                definition,
                in: context,
                playedGrace: SmartPlaylistResolver.displayedPlayedGrace,
                caller: .playlistDetail
            )) ?? []
            episodeIDs = episodes.map(\.objectID)
        }
        return Self(
            playlistID: playlist.objectID,
            itemCount: playlist.itemCount,
            knownDuration: playlist.knownDuration,
            hasContent: !episodeIDs.isEmpty,
            items: [],
            episodeIDs: episodeIDs,
            artworkPodcastIDs: artwork
        )
    }
}

/// A `PlaylistDetailSnapshot` resolved to main-context objects (no fetching: faults only),
/// ready for the detail screen to render.
struct PlaylistDetailState {
    struct Row: Identifiable {
        let item: PlaylistItem
        let duration: TimeInterval?
        var id: NSManagedObjectID { item.objectID }
    }

    let snapshot: PlaylistDetailSnapshot
    let rows: [Row]
    let episodes: [Episode]
    let artworkPodcasts: [Podcast]

    var hasContent: Bool { snapshot.hasContent }

    /// Rows/episodes whose objects were deleted since the snapshot was built are dropped here
    /// (a cheap flag check) until the follow-up snapshot arrives.
    var liveRows: [Row] { rows.filter { !$0.item.isDeleted && $0.item.managedObjectContext != nil } }
    var liveEpisodes: [Episode] { episodes.filter { !$0.isDeleted && $0.managedObjectContext != nil } }

    @MainActor
    static func resolve(_ snapshot: PlaylistDetailSnapshot, in context: NSManagedObjectContext) -> Self {
        func object<T: NSManagedObject>(_ id: NSManagedObjectID, as type: T.Type) -> T? {
            guard let object = context.object(with: id) as? T, !object.isDeleted else { return nil }
            return object
        }
        return Self(
            snapshot: snapshot,
            rows: snapshot.items.compactMap { entry in
                object(entry.id, as: PlaylistItem.self).map { Row(item: $0, duration: entry.duration) }
            },
            episodes: snapshot.episodeIDs.compactMap { object($0, as: Episode.self) },
            artworkPodcasts: snapshot.artworkPodcastIDs.compactMap { object($0, as: Podcast.self) }
        )
    }

    func reordered(_ rows: [Row]) -> Self {
        Self(snapshot: snapshot, rows: rows, episodes: episodes, artworkPodcasts: artworkPodcasts)
    }
}

@MainActor
final class PlaylistViewModel: ObservableObject {
    @Published var playlists: [Playlist] = [] {
        didSet { partitionPlaylists() }
    }
    /// Cached splits of `playlists`, refreshed whenever it changes, so views don't filter per body.
    private(set) var systemPlaylists: [Playlist] = []
    private(set) var userPlaylists: [Playlist] = []
    private(set) var manualPlaylists: [Playlist] = []
    @Published private(set) var rowSnapshots: [NSManagedObjectID: PlaylistRowSnapshot] = [:]
    @Published private(set) var detailState: PlaylistDetailState?
    private var rowSnapshotTask: Task<Void, Never>?
    private var detailSnapshotTask: Task<Void, Never>?
    private var detailPlaylistID: NSManagedObjectID?
    private var detailRefreshPending = false
    /// Screens currently showing row summaries (library list, add-to-playlist sheet).
    private var rowSummaryClients: Set<String> = []
    private var rowSummariesActive: Bool { !rowSummaryClients.isEmpty }
    private var rowRefreshPending = false
    private var rowSaveObservers: [NSObjectProtocol] = []
    #if DEBUG
    private(set) var rowSnapshotBuildCount = 0
    #endif

    @Published var sortOption: PlaylistSortOption = .recentlyUpdated {
        didSet { loadPlaylists() }
    }
    @Published var searchText = "" {
        didSet { loadPlaylists() }
    }
    @Published var showCreateSheet = false
    @Published var showManualNameSheet = false
    @Published var showCreateSmartSheet = false
    @Published var playlistToRename: Playlist?
    @Published var smartPlaylistToEdit: Playlist?
    @Published var addSource: PlaylistAddSource?
    @Published var addItemsTarget: PlaylistAddItemsTarget?
    @Published var errorMessage: String?
    /// The playlist created most recently, so the library list can scroll it into view.
    @Published private(set) var lastCreatedPlaylistID: NSManagedObjectID?

    private let service: PlaylistService
    private let viewContext: NSManagedObjectContext
    private var didSeedDefaults = false
    private var resolvedEpisodesCache: [NSManagedObjectID: SmartPlaylistSnapshot] = [:]
    private var cancellables = Set<AnyCancellable>()

    init(service: PlaylistService? = nil, viewContext: NSManagedObjectContext = PersistenceController.shared.viewContext) {
        self.viewContext = viewContext
        self.service = service ?? PlaylistService(viewContext: viewContext)
        observeSmartPlaylistInvalidations()
        startReleaseWindowRefreshTimer()
        loadPlaylists()
    }

    var hasError: Bool {
        errorMessage != nil
    }

    func loadPlaylists() {
        let interval = PerformanceLogger.shared.beginInterval(
            "PlaylistViewModel.loadPlaylists",
            metadata: "sort=\(sortOption.rawValue), searchLength=\(searchText.count)"
        )
        var resultCount = 0
        defer {
            PerformanceLogger.shared.endInterval(interval, result: "count=\(resultCount)")
        }

        resolvedEpisodesCache.removeAll()
        do {
            if !didSeedDefaults {
                try service.seedDefaultSmartPlaylistsIfNeeded()
                try service.expandLegacyWholeShowItemsIfNeeded()
                didSeedDefaults = true
            }
            let fetched = try service.fetchPlaylists(sort: sortOption, searchText: searchText)
            // Every Core Data save calls this; publishing an identical list would still
            // re-render every screen that observes the playlists.
            if fetched != playlists { playlists = fetched } else { partitionPlaylists() }
            resultCount = playlists.count
            SmartPlaylistInvalidationCenter.shared.rebuildIndex(from: playlists)
            rebuildRowSnapshots()
            rebuildDetailSnapshot()
        } catch {
            present(error)
        }
    }

    func artworkPodcasts(for playlist: Playlist) -> [Podcast] {
        (rowSnapshots[playlist.objectID]?.artworkPodcastIDs ?? []).compactMap {
            try? viewContext.existingObject(with: $0) as? Podcast
        }
    }

    func activateRowSummaries(client: String = "library") {
        guard rowSummaryClients.insert(client).inserted else { return }
        updateChangeObservers()
        loadPlaylists()
    }

    func deactivateRowSummaries(client: String = "library") {
        rowSummaryClients.remove(client)
        if rowSummaryClients.isEmpty { rowRefreshPending = false }
        updateChangeObservers()
        // Let a dispatched context read finish; cancelling cannot stop it and wastes the result.
    }

    private func partitionPlaylists() {
        systemPlaylists = playlists.filter { $0.isSystemPlaylist }
        userPlaylists = playlists.filter { !$0.isSystemPlaylist }
        manualPlaylists = playlists.filter { !$0.isSmartPlaylist }
    }

    // MARK: Detail snapshot

    /// The detail snapshot for `playlist`, or nil while the first build is in flight.
    func detailState(for playlist: Playlist) -> PlaylistDetailState? {
        detailState?.snapshot.playlistID == playlist.objectID ? detailState : nil
    }

    func activateDetail(for playlist: Playlist) {
        detailPlaylistID = playlist.objectID
        if detailState?.snapshot.playlistID != playlist.objectID { detailState = nil }
        updateChangeObservers()
        rebuildDetailSnapshot()
    }

    func deactivateDetail(for playlist: Playlist) {
        guard detailPlaylistID == playlist.objectID else { return }
        detailPlaylistID = nil
        detailRefreshPending = false
        updateChangeObservers()
    }

    func waitForDetailSnapshot() async { await detailSnapshotTask?.value }

    func rebuildDetailSnapshot() {
        guard detailPlaylistID != nil else { return }
        detailRefreshPending = true
        guard detailSnapshotTask == nil else { return }
        detailSnapshotTask = Task { [weak self] in
            guard let self else { return }
            defer { detailSnapshotTask = nil }
            repeat {
                detailRefreshPending = false
                guard let id = detailPlaylistID, !id.isTemporaryID,
                      let coordinator = viewContext.persistentStoreCoordinator else { return }
                let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
                context.persistentStoreCoordinator = coordinator
                let snapshot: PlaylistDetailSnapshot? = await context.perform {
                    let interval = PerformanceLogger.shared.beginInterval("PlaylistViewModel.detailSnapshot")
                    var outcome = PerformanceOutcome.failure
                    defer { PerformanceLogger.shared.endInterval(interval, outcome: outcome, items: 1, budgetMs: 100) }
                    // A playlist deleted while the screen is closing has nothing to show.
                    guard let playlist = try? context.existingObject(with: id) as? Playlist, !playlist.isDeleted else { return nil }
                    let built = PlaylistDetailSnapshot.build(for: playlist)
                    outcome = .success
                    return built
                }
                guard detailPlaylistID == id, let snapshot else { continue }
                detailState = PlaylistDetailState.resolve(snapshot, in: viewContext)
            } while detailRefreshPending && detailPlaylistID != nil
        }
    }

    /// Row-level change observers run while either the list summaries or a detail screen is showing.
    private func updateChangeObservers() {
        let needed = rowSummariesActive || detailPlaylistID != nil
        if needed {
            if rowSaveObservers.isEmpty { observeRowChanges() }
        } else {
            for observer in rowSaveObservers { NotificationCenter.default.removeObserver(observer) }
            rowSaveObservers.removeAll()
        }
    }

    deinit {
        for observer in rowSaveObservers { NotificationCenter.default.removeObserver(observer) }
    }

    func waitForRowSnapshots() async { await rowSnapshotTask?.value }

    func rebuildRowSnapshots() {
        guard rowSummariesActive else { return }
        rowRefreshPending = true
        guard rowSnapshotTask == nil else { return }
        rowSnapshotTask = Task { [weak self] in
            guard let self else { return }
            defer { rowSnapshotTask = nil }
            repeat {
                // Fixed window from the first request: later events never push its deadline back.
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard rowSummariesActive else { return }
                rowRefreshPending = false
                loadPlaylists()
                // loadPlaylists requested the same snapshot, so consume that request.
                rowRefreshPending = false
                let ids = playlists.map(\.objectID).filter { !$0.isTemporaryID }
                guard let coordinator = viewContext.persistentStoreCoordinator else { return }
                let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
                context.persistentStoreCoordinator = coordinator
                #if DEBUG
                rowSnapshotBuildCount += 1
                #endif
                do {
                    let snapshots = try await context.perform {
                        let interval = PerformanceLogger.shared.beginInterval("PlaylistViewModel.rowSnapshots")
                        var outcome = PerformanceOutcome.failure
                        defer { PerformanceLogger.shared.endInterval(interval, outcome: outcome, items: ids.count, budgetMs: 100) }
                        var result: [NSManagedObjectID: PlaylistRowSnapshot] = [:]
                        for id in ids {
                            if let playlist = try context.existingObject(with: id) as? Playlist, !playlist.isDeleted {
                                result[id] = PlaylistRowSnapshot.build(for: playlist)
                            }
                        }
                        outcome = .success
                        return result
                    }
                    guard rowSummariesActive else { return }
                    // Publish completed work even during a burst, then perform one follow-up
                    // pass if anything changed. Only one context read can be in flight.
                    let visibleIDs = Set(playlists.map(\.objectID))
                    rowSnapshots = snapshots.filter { visibleIDs.contains($0.key) }
                } catch {
                    guard rowSummariesActive else { return }
                    present(error) // retain last good rows
                }
            } while rowRefreshPending && rowSummariesActive
        }
    }

    /// Local edits have keys at ObjectsDidChange. Refreshed objects from merges
    /// do not; their save is classified separately at WillSave on its own queue.
    nonisolated static func requiresRowRefresh(_ notification: Notification) -> Bool {
        let inserted = notification.userInfo?[NSInsertedObjectsKey] as? Set<NSManagedObject> ?? []
        let deleted = notification.userInfo?[NSDeletedObjectsKey] as? Set<NSManagedObject> ?? []
        let updated = notification.userInfo?[NSUpdatedObjectsKey] as? Set<NSManagedObject> ?? []
        let relevant: Set<String> = ["Playlist", "PlaylistItem", "Episode", "Podcast", "EpisodeWatchSyncState"]
        if inserted.union(deleted).contains(where: { relevant.contains($0.entity.name ?? "") }) { return true }
        return updated.contains { PlaylistSaveClassifier.relevant($0, keys: Set($0.changedValuesForCurrentEvent().keys)) }
    }

    private func observeRowChanges() {
        guard let coordinator = viewContext.persistentStoreCoordinator else { return }
        let classifier = PlaylistSaveClassifier()
        let center = NotificationCenter.default
        rowSaveObservers.append(center.addObserver(forName: .NSManagedObjectContextWillSave, object: nil, queue: nil) { notification in
            guard let context = notification.object as? NSManagedObjectContext,
                  context.persistentStoreCoordinator === coordinator else { return }
            classifier.willSave(context)
        })
        rowSaveObservers.append(center.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { [weak self] notification in
            guard let context = notification.object as? NSManagedObjectContext,
                  context.persistentStoreCoordinator === coordinator,
                  classifier.didSave(context) else { return }
            // No managed objects cross queues; only this classified signal does.
            Task { @MainActor [weak self] in self?.scheduleRowReload() }
        })
        rowSaveObservers.append(center.addObserver(forName: .NSManagedObjectContextObjectsDidChange, object: viewContext, queue: nil) { [weak self] notification in
            guard Self.requiresRowRefresh(notification) else { return }
            Task { @MainActor [weak self] in self?.scheduleRowReload() }
        })
    }

    private func scheduleRowReload() {
        rebuildRowSnapshots()
        rebuildDetailSnapshot()
    }

    @discardableResult
    func createPlaylist(title: String) -> Playlist? {
        do {
            let playlist = try service.createPlaylist(title: title)
            loadPlaylists()
            lastCreatedPlaylistID = playlist.objectID
            return playlist
        } catch {
            present(error)
            return nil
        }
    }

    @discardableResult
    func createSmartPlaylist(title: String, definition: SmartPlaylistDefinition) -> Playlist? {
        do {
            let playlist = try service.createSmartPlaylist(title: title, definition: definition)
            loadPlaylists()
            lastCreatedPlaylistID = playlist.objectID
            return playlist
        } catch {
            present(error)
            return nil
        }
    }

    func updateSmartPlaylist(_ playlist: Playlist, definition: SmartPlaylistDefinition) {
        do {
            try service.updateSmartPlaylist(playlist, definition: definition)
            loadPlaylists()
        } catch {
            present(error)
        }
    }

    func resolvedEpisodes(for playlist: Playlist, maxLimit: Int? = nil) -> [Episode] {
        let cacheKey = playlist.objectID
        let contentVersion = SmartPlaylistInvalidationCenter.shared.contentVersion
        let interval = PerformanceLogger.shared.beginInterval(
            "PlaylistViewModel.resolvedEpisodes",
            metadata: "playlist=\(playlist.displayTitle), maxLimit=\(maxLimit.map(String.init) ?? "nil")"
        )
        var source = "fetch"
        var resultCount = 0
        defer {
            PerformanceLogger.shared.endInterval(
                interval,
                result: "source=\(source), count=\(resultCount), contentVersion=\(contentVersion)"
            )
        }

        // Cache hit only when the snapshot was built against the current
        // contentVersion. The notification observer clears entries on
        // invalidation, but it runs on RunLoop.main; this synchronous version
        // check is a backstop so a re-entrant read never serves stale episodes
        // before the observer has a chance to run.
        if maxLimit == nil,
           let cached = resolvedEpisodesCache[cacheKey],
           cached.contentVersion == contentVersion {
            let episodes = cached.episodes(in: viewContext)
            source = "cache"
            resultCount = episodes.count
            return episodes
        }

        do {
            let episodes = try service.resolveEpisodes(for: playlist, maxLimit: maxLimit)
            resultCount = episodes.count
            if maxLimit == nil {
                resolvedEpisodesCache[cacheKey] = SmartPlaylistSnapshot(
                    playlistID: playlist.objectID,
                    episodeIDs: episodes.map(\.objectID),
                    builtAt: Date(),
                    contentVersion: contentVersion
                )
            }
            return episodes
        } catch {
            present(error)
            return []
        }
    }

    func rename(_ playlist: Playlist, title: String) {
        do {
            try service.rename(playlist, title: title)
            loadPlaylists()
        } catch {
            present(error)
        }
    }

    func delete(_ playlist: Playlist) {
        do {
            try service.delete(playlist)
            loadPlaylists()
        } catch {
            present(error)
        }
    }

    func addEpisode(_ episode: Episode, to playlist: Playlist) {
        do {
            try service.addEpisode(episode, to: playlist)
            loadPlaylists()
        } catch PlaylistServiceError.duplicateEpisode {
            removeEpisode(episode, from: playlist)
        } catch {
            present(error)
        }
    }

    func addPodcast(_ podcast: Podcast, to playlist: Playlist) {
        do {
            try service.addPodcast(podcast, to: playlist)
            loadPlaylists()
        } catch PlaylistServiceError.duplicatePodcast {
            // Every episode of this show is already present — toggling off removes them.
            removePodcast(podcast, from: playlist)
        } catch PlaylistServiceError.podcastHasNoEpisodes {
            // Nothing to add and nothing to toggle off — tell the user why instead
            // of letting the tap look like it did nothing.
            present(PlaylistServiceError.podcastHasNoEpisodes)
        } catch {
            present(error)
        }
    }

    func remove(_ item: PlaylistItem) {
        do {
            try service.remove(item)
            loadPlaylists()
        } catch {
            present(error)
        }
    }

    func setSyncToWatch(_ enabled: Bool, for playlist: Playlist) {
        do {
            try service.setSyncToWatch(enabled, for: playlist)
            loadPlaylists()
        } catch {
            present(error)
        }
    }

    func reorderItems(in playlist: Playlist, from source: IndexSet, to destination: Int) {
        // Offsets come from what the screen shows, so reorder that list (falling back to a fresh read).
        let shown = detailState(for: playlist)
        var rows = shown?.liveRows ?? []
        var items = shown == nil ? playlist.orderedItems : rows.map(\.item)
        items.move(fromOffsets: source, toOffset: destination)
        do {
            try service.reorderItems(in: playlist, to: items)
            // Show the new order immediately; the rebuilt snapshot confirms it.
            if let shown {
                rows.move(fromOffsets: source, toOffset: destination)
                detailState = shown.reordered(rows)
            }
            loadPlaylists()
        } catch {
            present(error)
        }
    }

    func contains(_ source: PlaylistAddSource, in playlist: Playlist) -> Bool {
        switch source {
        case .episode(let episode):
            return service.containsEpisode(episode, in: playlist)
        case .podcast(let podcast):
            return service.containsPodcast(podcast, in: playlist)
        case .season(_, let episodes):
            // A season is "in" the playlist once every one of its episodes is present.
            return !episodes.isEmpty && episodes.allSatisfy { service.containsEpisode($0, in: playlist) }
        }
    }

    func toggle(_ source: PlaylistAddSource, in playlist: Playlist) {
        switch source {
        case .episode(let episode):
            addEpisode(episode, to: playlist)
        case .podcast(let podcast):
            addPodcast(podcast, to: playlist)
        case .season(_, let episodes):
            addEpisodes(episodes, to: playlist)
        }
    }

    /// Adds a whole season's episodes to the playlist in one batch. Add-only:
    /// episodes already present are skipped rather than removed, so tapping a
    /// season that is partly present tops it up.
    func addEpisodes(_ episodes: [Episode], to playlist: Playlist) {
        do {
            try service.addEpisodes(episodes, to: playlist)
            loadPlaylists()
        } catch {
            present(error)
        }
    }

    private func removeEpisode(_ episode: Episode, from playlist: Playlist) {
        do {
            try service.removeEpisode(episode, from: playlist)
            loadPlaylists()
        } catch {
            present(error)
        }
    }

    private func removePodcast(_ podcast: Podcast, from playlist: Playlist) {
        do {
            try service.removePodcast(podcast, from: playlist)
            loadPlaylists()
        } catch {
            present(error)
        }
    }

    private func present(_ error: Error) {
        errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func observeSmartPlaylistInvalidations() {
        NotificationCenter.default.publisher(for: .smartPlaylistContentDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                self?.handleSmartPlaylistInvalidation(notification)
            }
            .store(in: &cancellables)
    }

    private func startReleaseWindowRefreshTimer() {
        Timer.publish(every: 3600, on: .main, in: .common)
            .autoconnect()
            .sink { _ in
                SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.timeWindow)
            }
            .store(in: &cancellables)
    }

    private func handleSmartPlaylistInvalidation(_ notification: Notification) {
        let invalidatesAll = notification.userInfo?[SmartPlaylistInvalidationCenter.invalidatesAllUserInfoKey] as? Bool ?? true
        if invalidatesAll {
            resolvedEpisodesCache.removeAll()
        } else if let ids = notification.userInfo?[SmartPlaylistInvalidationCenter.playlistIDsUserInfoKey] as? Set<NSManagedObjectID> {
            for id in ids {
                resolvedEpisodesCache.removeValue(forKey: id)
            }
        }
        scheduleRowReload()
    }
}

// MARK: - EpisodeActionProvider Conformance

extension PodcastViewModel: EpisodeActionProvider {
    func markPlayed(_ episode: Episode) {
        markAsPlayed(episode)
    }

    func markUnplayed(_ episode: Episode) {
        markAsUnplayed(episode)
    }

    func addToOnDeck(_ episode: Episode) {
        // On Deck membership is now driven by the `onDeck` system smart playlist.
        // Retained as a protocol conformance stub; removed when OnDeckService is deleted.
    }
}

// MARK: - Preview Helpers

#if DEBUG
extension PodcastViewModel {
    static var preview: PodcastViewModel {
        let vm = PodcastViewModel()
        return vm
    }
}
#endif
