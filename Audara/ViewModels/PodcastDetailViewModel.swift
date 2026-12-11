//
//  PodcastDetailViewModel.swift
//  Audara
//
//  View model for unified podcast detail (subscribed + discovery)
//

import Foundation
import Combine
import FeedKit

enum PodcastDetailSource {
    case subscribed(Podcast)
    case discovered(DiscoveredPodcast)
}

struct PreviewEpisode: Identifiable {
    let id: String
    let title: String
    let description: String?
    let pubDate: Date?
    let duration: TimeInterval
    let enclosureURL: String?
    let artworkURL: String?
    let seasonNumber: Int?
    let episodeNumber: Int?
    var isPlayed: Bool = false
}

struct PreviewFeedSnapshot {
    let episodes: [PreviewEpisode]
    let feedTitle: String?
    let feedAuthor: String?
    let feedDescription: String?
    let feedArtworkURL: String?
    let feedShowType: String?
}

@MainActor
final class FeedPreviewCache {
    static let shared = FeedPreviewCache()
    private static let countLimit = 20

    private var cache: [String: PreviewFeedSnapshot] = [:]
    // Insertion-ordered keys for LRU eviction
    private var insertionOrder: [String] = []

    func snapshot(for feedURL: String) -> PreviewFeedSnapshot? {
        cache[feedURL]
    }

    func store(_ snapshot: PreviewFeedSnapshot, for feedURL: String) {
        if cache[feedURL] != nil {
            insertionOrder.removeAll { $0 == feedURL }
        }
        insertionOrder.append(feedURL)
        cache[feedURL] = snapshot

        while cache.count > Self.countLimit, let oldest = insertionOrder.first {
            cache.removeValue(forKey: oldest)
            insertionOrder.removeFirst()
        }
    }
}

@MainActor
final class PodcastDetailViewModel: ObservableObject {

    @Published var previewEpisodes: [PreviewEpisode] = []
    @Published var previewPlayablesById: [String: PreviewPlayableEpisode] = [:]
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var isSubscribed = false
    @Published var isSubscribing = false
    @Published var subscribedPodcast: Podcast?

    @Published var feedTitle: String?
    @Published var feedAuthor: String?
    @Published var feedDescription: String?
    @Published var feedArtworkURL: String?
    @Published var previewShowType: String?

    @Published var totalPreviewEpisodeCount: Int = 0
    @Published var isLoadingMorePreviewEpisodes = false

    private let pageSize = 50
    private var allPreviewEpisodes: [PreviewEpisode] = []

    var hasMorePreviewEpisodes: Bool {
        previewEpisodes.count < totalPreviewEpisodeCount
    }

    private let source: PodcastDetailSource
    private let discoveredPodcast: DiscoveredPodcast?
    private let subscribedSourcePodcast: Podcast?
    private weak var podcastViewModel: PodcastViewModel?
    private var cancellables = Set<AnyCancellable>()

    init(source: PodcastDetailSource, podcastViewModel: PodcastViewModel) {
        self.source = source
        self.podcastViewModel = podcastViewModel

        switch source {
        case .subscribed(let podcast):
            self.subscribedSourcePodcast = podcast
            self.discoveredPodcast = nil
            self.subscribedPodcast = podcast
            self.isSubscribed = true
        case .discovered(let podcast):
            self.subscribedSourcePodcast = nil
            self.discoveredPodcast = podcast
            let normalized = Self.normalizeFeedURL(podcast.feedURL)
            let match = podcastViewModel.podcasts.first {
                Self.normalizeFeedURL($0.feedURL ?? "") == normalized
            }
            self.subscribedPodcast = match
            self.isSubscribed = match != nil
        }

        observeSubscriptions()
    }

    var displayTitle: String {
        if let podcast = subscribedPodcast ?? subscribedSourcePodcast {
            return podcast.title ?? "Unknown Podcast"
        }
        if let podcast = discoveredPodcast {
            return feedTitle ?? podcast.title
        }
        return "Podcast"
    }

    var displayAuthor: String {
        if let podcast = subscribedPodcast ?? subscribedSourcePodcast {
            return podcast.author ?? ""
        }
        if let podcast = discoveredPodcast {
            return feedAuthor ?? podcast.author
        }
        return ""
    }

    var displayDescription: String {
        if let podcast = subscribedPodcast ?? subscribedSourcePodcast {
            return podcast.desc ?? ""
        }
        if let podcast = discoveredPodcast {
            return feedDescription ?? podcast.description
        }
        return ""
    }

    var displayArtworkData: Data? {
        if let podcast = subscribedPodcast ?? subscribedSourcePodcast {
            return podcast.artworkData
        }
        return nil
    }

    var displayArtworkURL: String? {
        guard displayArtworkData == nil else { return nil }
        if let podcast = subscribedPodcast ?? subscribedSourcePodcast {
            return podcast.artworkURL
        }
        if let podcast = discoveredPodcast {
            return feedArtworkURL ?? podcast.artworkURL
        }
        return nil
    }

    /// Stable cache key for artwork — uses Core Data UUID for subscribed podcasts,
    /// normalized feed URL for discovered podcasts. Ensures ArtworkCache hits on
    /// re-renders for data-backed artwork (the common subscribed-podcast path).
    var displayArtworkCacheKey: String {
        if let podcast = subscribedPodcast ?? subscribedSourcePodcast,
           let uuid = podcast.id?.uuidString {
            return uuid
        }
        if let podcast = discoveredPodcast {
            return "discovered-\(podcast.id)"
        }
        return "podcast-artwork-placeholder"
    }

    func loadFeedIfNeeded() async {
        guard case .discovered(let podcast) = source else { return }
        guard previewEpisodes.isEmpty, !isLoading else { return }

        let normalizedFeedURL = Self.normalizeFeedURL(podcast.feedURL)

        if let cached = FeedPreviewCache.shared.snapshot(for: normalizedFeedURL) {
            allPreviewEpisodes = cached.episodes
            totalPreviewEpisodeCount = allPreviewEpisodes.count
            previewEpisodes = Array(allPreviewEpisodes.prefix(pageSize))
            feedTitle = cached.feedTitle
            feedAuthor = cached.feedAuthor
            feedDescription = cached.feedDescription
            feedArtworkURL = cached.feedArtworkURL
            previewShowType = cached.feedShowType
            rebuildPreviewPlayables()
            return
        }

        await fetchAndProcessFeed(feedURLString: podcast.feedURL, normalizedFeedURL: normalizedFeedURL)
    }

    func reloadFeed() async {
        guard case .discovered = source else { return }
        guard let feedURLString = discoveredPodcast?.feedURL else { return }
        await fetchAndProcessFeed(feedURLString: feedURLString,
                                  normalizedFeedURL: Self.normalizeFeedURL(feedURLString))
    }

    private func fetchAndProcessFeed(feedURLString: String, normalizedFeedURL: String) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        guard let feedURL = URL(string: feedURLString) else {
            errorMessage = "Invalid feed URL"
            return
        }

        do {
            var request = URLRequest(url: feedURL)
            request.timeoutInterval = 30

            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                errorMessage = "Failed to load feed"
                return
            }

            let feed = try await Task.detached(priority: .userInitiated) {
                try Feed(data: data)
            }.value

            processFeed(feed)
            saveFeedPreviewToCache(normalizedFeedURL: normalizedFeedURL)
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func subscribe() async -> Podcast? {
        guard let podcastViewModel,
              case .discovered(let podcast) = source,
              !isSubscribed,
              !isSubscribing else { return subscribedPodcast }

        isSubscribing = true
        defer { isSubscribing = false }

        do {
            let result = try await podcastViewModel.podcastService.subscribe(to: podcast.feedURL)
            subscribedPodcast = result
            isSubscribed = true
            errorMessage = nil
            podcastViewModel.loadPodcasts()
            podcastViewModel.loadEpisodes(for: result)
            return result
        } catch PodcastServiceError.alreadySubscribed {
            refreshSubscriptionState()
            return subscribedPodcast
        } catch {
            errorMessage = "Failed to subscribe: \(error.localizedDescription)"
            return nil
        }
    }

    func unsubscribe() {
        guard let podcastViewModel else { return }
        guard let podcast = subscribedPodcast ?? subscribedSourcePodcast else { return }

        podcastViewModel.unsubscribe(from: podcast)
        subscribedPodcast = nil
        if case .subscribed = source {
            isSubscribed = false
        } else {
            refreshSubscriptionState()
        }
    }

    private func processFeed(_ feed: Feed) {
        switch feed {
        case .rss(let rssFeed):
            processRSSFeed(rssFeed)
        case .atom(let atomFeed):
            processAtomFeed(atomFeed)
        case .json(let jsonFeed):
            processJSONFeed(jsonFeed)
        }

        rebuildPreviewPlayables()
    }

    private func saveFeedPreviewToCache(normalizedFeedURL: String) {
        let snapshot = PreviewFeedSnapshot(
            episodes: allPreviewEpisodes,
            feedTitle: feedTitle,
            feedAuthor: feedAuthor,
            feedDescription: feedDescription,
            feedArtworkURL: feedArtworkURL,
            feedShowType: previewShowType
        )
        FeedPreviewCache.shared.store(snapshot, for: normalizedFeedURL)
    }

    private func processRSSFeed(_ rssFeed: RSSFeed) {
        if let channel = rssFeed.channel {
            feedTitle = channel.title
            feedAuthor = channel.iTunes?.author ?? channel.managingEditor
            feedDescription = channel.iTunes?.subtitle ?? channel.description
            feedArtworkURL = channel.iTunes?.image?.attributes?.href ?? channel.image?.url
            previewShowType = PodcastEpisodeOrdering.normalizedShowType(channel.iTunes?.type)
        }

        guard let items = rssFeed.channel?.items else { return }

        let mappedEpisodes: [PreviewEpisode] = items.compactMap { item in
            guard let guid = item.guid?.text ?? item.link else { return nil }
            return makePreviewEpisode(
                id: guid,
                title: item.title ?? "Untitled",
                description: item.iTunes?.subtitle ?? item.description,
                pubDate: item.pubDate,
                duration: item.iTunes?.duration ?? 0,
                enclosureURL: item.enclosure?.attributes?.url,
                artworkURL: item.iTunes?.image?.attributes?.href,
                seasonNumber: parseSeasonNumber(item.iTunes?.season),
                episodeNumber: parseEpisodeNumber(item.iTunes?.episode)
            )
        }

        previewEpisodes = PodcastEpisodeOrdering.orderedPreviewEpisodes(
            mappedEpisodes,
            showType: previewShowType
        )
        allPreviewEpisodes = previewEpisodes
        totalPreviewEpisodeCount = allPreviewEpisodes.count
        previewEpisodes = Array(allPreviewEpisodes.prefix(pageSize))
    }

    private func processAtomFeed(_ atomFeed: AtomFeed) {
        feedTitle = atomFeed.title?.text
        feedAuthor = atomFeed.authors?.first?.name
        feedDescription = atomFeed.subtitle?.text
        feedArtworkURL = atomFeed.icon ?? atomFeed.logo
        previewShowType = nil

        guard let entries = atomFeed.entries else { return }

        let mappedEpisodes: [PreviewEpisode] = entries.compactMap { entry in
            guard let guid = entry.id else { return nil }
            let enclosureURL = entry.links?.first(where: { $0.attributes?.rel == "enclosure" })?.attributes?.href
            return makePreviewEpisode(
                id: guid,
                title: entry.title ?? "Untitled",
                description: entry.summary?.text ?? entry.content?.text,
                pubDate: entry.published ?? entry.updated,
                duration: 0,
                enclosureURL: enclosureURL,
                artworkURL: nil,
                seasonNumber: nil,
                episodeNumber: nil
            )
        }

        previewEpisodes = PodcastEpisodeOrdering.orderedPreviewEpisodes(
            mappedEpisodes,
            showType: previewShowType
        )
        allPreviewEpisodes = previewEpisodes
        totalPreviewEpisodeCount = allPreviewEpisodes.count
        previewEpisodes = Array(allPreviewEpisodes.prefix(pageSize))
    }

    private func processJSONFeed(_ jsonFeed: JSONFeed) {
        feedTitle = jsonFeed.title
        feedAuthor = jsonFeed.author?.name
        feedDescription = jsonFeed.description
        feedArtworkURL = jsonFeed.icon ?? jsonFeed.favicon
        previewShowType = nil

        guard let items = jsonFeed.items else { return }

        let mappedEpisodes: [PreviewEpisode] = items.compactMap { item in
            guard let guid = item.id else { return nil }
            let validAttachment = item.attachments?.first {
                Self.validatedPlayableURLString($0.url) != nil
            }
            let duration: TimeInterval
            if let seconds = validAttachment?.durationInSeconds {
                duration = Double(seconds)
            } else {
                duration = 0
            }
            return makePreviewEpisode(
                id: guid,
                title: item.title ?? "Untitled",
                description: item.summary ?? item.contentText,
                pubDate: item.datePublished,
                duration: duration,
                enclosureURL: validAttachment?.url,
                artworkURL: nil,
                seasonNumber: nil,
                episodeNumber: nil
            )
        }

        previewEpisodes = PodcastEpisodeOrdering.orderedPreviewEpisodes(
            mappedEpisodes,
            showType: previewShowType
        )
        allPreviewEpisodes = previewEpisodes
        totalPreviewEpisodeCount = allPreviewEpisodes.count
        previewEpisodes = Array(allPreviewEpisodes.prefix(pageSize))
    }

    private func makePreviewEpisode(
        id: String,
        title: String,
        description: String?,
        pubDate: Date?,
        duration: TimeInterval,
        enclosureURL: String?,
        artworkURL: String?,
        seasonNumber: Int?,
        episodeNumber: Int?
    ) -> PreviewEpisode? {
        guard let playableURL = Self.validatedPlayableURLString(enclosureURL) else {
            return nil
        }

        return PreviewEpisode(
            id: id,
            title: title,
            description: description,
            pubDate: pubDate,
            duration: duration,
            enclosureURL: playableURL,
            artworkURL: artworkURL,
            seasonNumber: seasonNumber,
            episodeNumber: episodeNumber
        )
    }

    private func rebuildPreviewPlayables() {
        var result: [String: PreviewPlayableEpisode] = [:]
        let podcastTitle = displayTitle
        let podcastAuthor = displayAuthor

        for episode in allPreviewEpisodes {
            guard let urlString = episode.enclosureURL,
                  let url = URL(string: urlString) else {
                continue
            }

            let playable = PreviewPlayableEpisode(
                title: episode.title,
                podcastTitle: podcastTitle,
                podcastAuthor: podcastAuthor,
                subtitle: episode.description,
                artworkData: nil,
                duration: episode.duration,
                streamURL: url
            )
            result[episode.id] = playable
        }

        previewPlayablesById = result
    }

    func loadMorePreviewEpisodesIfNeeded(currentIndex: Int) {
        guard currentIndex >= previewEpisodes.count - 10 else { return }
        guard previewEpisodes.count < totalPreviewEpisodeCount else { return }
        guard !isLoadingMorePreviewEpisodes else { return }

        isLoadingMorePreviewEpisodes = true
        let nextEnd = min(previewEpisodes.count + pageSize, totalPreviewEpisodeCount)
        previewEpisodes.append(contentsOf: allPreviewEpisodes[previewEpisodes.count..<nextEnd])
        isLoadingMorePreviewEpisodes = false
    }

    private func observeSubscriptions() {
        guard case .discovered(let podcast) = source else { return }
        guard let podcastViewModel else { return }

        let normalized = Self.normalizeFeedURL(podcast.feedURL)
        podcastViewModel.$podcasts
            .receive(on: RunLoop.main)
            .sink { [weak self] podcasts in
                guard let self else { return }
                let match = podcasts.first { Self.normalizeFeedURL($0.feedURL ?? "") == normalized }
                self.subscribedPodcast = match
                self.isSubscribed = match != nil
            }
            .store(in: &cancellables)
    }

    private func refreshSubscriptionState() {
        guard case .discovered(let podcast) = source else { return }
        guard let podcastViewModel else { return }

        let normalized = Self.normalizeFeedURL(podcast.feedURL)
        let match = podcastViewModel.podcasts.first { Self.normalizeFeedURL($0.feedURL ?? "") == normalized }
        subscribedPodcast = match
        isSubscribed = match != nil
    }

    private static func normalizeFeedURL(_ url: String) -> String {
        PodcastService.normalizeURL(url)
    }

    private static func validatedPlayableURLString(_ rawValue: String?) -> String? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme) else {
            return nil
        }

        return url.absoluteString
    }

    private func parseSeasonNumber(_ value: Int?) -> Int? {
        guard let value else { return nil }
        return value
    }

    private func parseEpisodeNumber(_ value: String?) -> Int? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty,
              let parsed = Int(value) else {
            return nil
        }

        return parsed
    }
}
