//
//  PodcastDiscoveryViewModel.swift
//  Audara
//
//  Created on 2026-02-07.
//
//  ViewModel for podcast discovery (search + trending)
//

import Foundation
import SwiftUI
import Combine

@MainActor
class PodcastDiscoveryViewModel: ObservableObject {

    // MARK: - Published Properties

    @Published var searchText = ""
    @Published var searchResults: [DiscoveredPodcast] = []
    @Published var trendingPodcasts: [DiscoveredPodcast] = []
    @Published var topChartPodcasts: [DiscoveredPodcast] = []
    @Published var isLoading = false
    @Published var isLoadingTrending = false
    @Published var isLoadingTopCharts = false
    @Published var errorMessage: String?
    @Published var showError = false

    /// Feed URLs currently in the process of subscribing (for per-row spinner)
    @Published var subscribingFeedURLs: Set<String> = []

    /// Feed URLs that finished subscribing this session (for checkmark animation)
    @Published var justSubscribedFeedURLs: Set<String> = []

    // Browse & filter state
    @Published var categories: [PodcastCategory] = []
    @Published var topCategories: [PodcastCategory] = []
    @Published var selectedCategory: PodcastCategory? = nil
    @Published var hideExplicit = false

    /// True when the restored snapshot is older than 24 hours and no fresh load has run yet.
    @Published var snapshotIsStale = false

    // Country detection (auto-detected from device locale)
    let userCountryCode: String
    let userCountryName: String

    // MARK: - Dependencies

    private let discoveryService: PodcastDiscoveryProviding
    private let userDefaults: UserDefaults
    private weak var podcastViewModel: PodcastViewModel?
    private var cancellables = Set<AnyCancellable>()
    private var searchTask: Task<Void, Never>?
    private let preferredLanguageCodes: [String]
    private var rankingSeedPodcasts: [DiscoveredPodcast] = []
    private var categoryActivityByID: [Int: Int]

    private static let categoryActivityStorageKey = "discover.categoryActivityByID.v1"
    static let topCategoryLimit = 8
    private static let minimumDepthForPreferredCategory = 2
    private static let editorialCategoryBoosts: [String: Int] = [
        "news": 8,
        "comedy": 7,
        "true crime": 6,
        "business": 5,
        "technology": 5,
        "health": 5,
        "education": 4,
        "society & culture": 4,
        "history": 4,
        "sports": 4
    ]

    // MARK: - Computed

    /// Cached set of feed URLs already subscribed in the user's library.
    /// Rebuilt automatically when the podcast list changes via Combine sink.
    private var subscribedFeedURLsCache: Set<String> = []
    private var favoriteFeedURLsCache: Set<String> = []

    var subscribedFeedURLs: Set<String> {
        subscribedFeedURLsCache
    }

    var categoryChips: [PodcastCategory] {
        Self.chipCategories(topCategories: topCategories, selectedCategory: selectedCategory)
    }

    func isSubscribed(_ podcast: DiscoveredPodcast) -> Bool {
        let normalizedFeedURL = PodcastService.normalizeURL(podcast.feedURL)
        return subscribedFeedURLs.contains(normalizedFeedURL) || justSubscribedFeedURLs.contains(normalizedFeedURL)
    }

    func isFavorite(_ podcast: DiscoveredPodcast) -> Bool {
        favoriteFeedURLsCache.contains(PodcastService.normalizeURL(podcast.feedURL))
    }

    func isSubscribing(_ podcast: DiscoveredPodcast) -> Bool {
        subscribingFeedURLs.contains(PodcastService.normalizeURL(podcast.feedURL))
    }

    // MARK: - Initialization

    convenience init(podcastViewModel: PodcastViewModel) {
        self.init(
            podcastViewModel: podcastViewModel,
            discoveryService: PodcastDiscoveryService.shared,
            userDefaults: .standard
        )
    }

    init(
        podcastViewModel: PodcastViewModel,
        discoveryService: PodcastDiscoveryProviding,
        preferredLanguagesOverride: [String]? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        let regionCode = Locale.current.region?.identifier ?? "us"
        self.userCountryCode = regionCode.lowercased()
        self.userCountryName = Locale.current.localizedString(forRegionCode: regionCode) ?? "United States"
        self.podcastViewModel = podcastViewModel
        self.discoveryService = discoveryService
        self.userDefaults = userDefaults
        self.preferredLanguageCodes = preferredLanguagesOverride ?? Self.languageCodes(from: Locale.preferredLanguages)
        self.categoryActivityByID = Self.loadCategoryActivity(from: userDefaults)

        // Debounced search pipeline
        $searchText
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .removeDuplicates()
            .sink { [weak self] query in
                guard let self else { return }
                self.searchTask?.cancel()
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.searchResults = []
                    self.errorMessage = nil
                    return
                }
                self.searchTask = Task { await self.performSearch(query) }
            }
            .store(in: &cancellables)

        // Rebuild cached subscribed feed URLs when podcast list changes
        self.podcastViewModel?.$podcasts
            .sink { [weak self] (podcasts: [Podcast]) in
                guard let self else { return }
                self.subscribedFeedURLsCache = Set(podcasts.compactMap { podcast in
                    guard let feedURL = podcast.feedURL, !feedURL.isEmpty else { return nil }
                    return PodcastService.normalizeURL(feedURL)
                })
                self.favoriteFeedURLsCache = Set(podcasts.compactMap { podcast in
                    guard podcast.isFavorite,
                          let feedURL = podcast.feedURL,
                          !feedURL.isEmpty else { return nil }
                    return PodcastService.normalizeURL(feedURL)
                })
            }
            .store(in: &cancellables)

        recomputeTopCategories()
        restoreSnapshot()
    }

    // MARK: - Public Methods

    func loadBrowseContent() async {
        let forceRefresh = snapshotIsStale
        async let topChartsTask: () = loadTopCharts(force: forceRefresh)
        async let trendingTask: () = loadTrending(force: forceRefresh)
        async let categoriesTask: () = loadCategories(force: forceRefresh)
        _ = await (topChartsTask, trendingTask, categoriesTask)
        saveSnapshot()
    }

    func loadTrending(force: Bool = false) async {
        guard force || trendingPodcasts.isEmpty else { return }
        isLoadingTrending = true
        defer { isLoadingTrending = false }

        trendingPodcasts = await trendingByLanguages(
            max: 50,
            category: selectedCategory?.name
        )
        if selectedCategory == nil {
            rankingSeedPodcasts = trendingPodcasts
            recomputeTopCategories()
        }
    }

    func loadTopCharts(force: Bool = false) async {
        guard force || topChartPodcasts.isEmpty else { return }
        isLoadingTopCharts = true
        defer { isLoadingTopCharts = false }

        do {
            topChartPodcasts = try await discoveryService.topCharts(country: userCountryCode, limit: 25)
        } catch {
            #if DEBUG
            print("⚠️ Failed to load top charts: \(error.localizedDescription)")
            #endif
        }
    }

    func loadCategories(force: Bool = false) async {
        guard force || categories.isEmpty else { return }
        do {
            let fetched = try await discoveryService.categories()
            categories = Self.deduplicatedCategories(from: fetched)
            recomputeTopCategories()
        } catch {
            #if DEBUG
            print("⚠️ Failed to load categories: \(error.localizedDescription)")
            #endif
        }
    }

    func selectCategory(_ category: PodcastCategory?) async {
        if selectedCategory?.id == category?.id {
            return
        }

        selectedCategory = category
        if let category {
            recordCategoryInteraction(category)
        }
        isLoadingTrending = true
        defer { isLoadingTrending = false }

        let updatedPodcasts: [DiscoveredPodcast]
        if let category {
            do {
                updatedPodcasts = try await discoveryService.topCharts(
                    country: userCountryCode,
                    categoryName: category.name,
                    limit: 50
                )
            } catch {
                #if DEBUG
                print("⚠️ Failed to load top charts for \(category.name): \(error.localizedDescription)")
                #endif
                return
            }
        } else {
            updatedPodcasts = await trendingByLanguages(max: 50, category: nil)
            rankingSeedPodcasts = updatedPodcasts
            recomputeTopCategories()
        }

        trendingPodcasts = updatedPodcasts
    }

    func recordCategoryInteraction(_ category: PodcastCategory) {
        categoryActivityByID[category.id, default: 0] += 1
        persistCategoryActivity()
        recomputeTopCategories()
    }

    func subscribe(to podcast: DiscoveredPodcast) async {
        guard let podcastViewModel else { return }
        guard !isSubscribed(podcast), !isSubscribing(podcast) else { return }

        let normalizedFeedURL = PodcastService.normalizeURL(podcast.feedURL)
        subscribingFeedURLs.insert(normalizedFeedURL)
        defer { subscribingFeedURLs.remove(normalizedFeedURL) }

        do {
            _ = try await podcastViewModel.podcastService.subscribe(to: podcast.feedURL)
            justSubscribedFeedURLs.insert(normalizedFeedURL)
            // Reload the podcast list so subscribedFeedURLs updates
            podcastViewModel.loadPodcasts()
        } catch PodcastServiceError.alreadySubscribed {
            justSubscribedFeedURLs.insert(normalizedFeedURL)
        } catch {
            errorMessage = "Failed to subscribe: \(error.localizedDescription)"
            showError = true
        }
    }

    func retry() {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            searchTask?.cancel()
            searchTask = Task { await performSearch(searchText) }
        } else {
            Task {
                async let topCharts: () = loadTopCharts()
                async let trending: () = loadTrending()
                _ = await (topCharts, trending)
            }
        }
    }

    // MARK: - Search results

    /// One entry per show: results sharing a podcast id, a feed URL (ignoring http/https, case and
    /// tracking parameters), or the same title and author (the same show listed under two feed
    /// addresses) collapse into the first one's position, keeping the entry that has artwork when
    /// the first has none.
    static func deduplicated(_ podcasts: [DiscoveredPodcast]) -> [DiscoveredPodcast] {
        func feedKey(_ podcast: DiscoveredPodcast) -> String {
            var key = PodcastService.normalizeURL(podcast.feedURL).lowercased()
            for prefix in ["https://", "http://"] where key.hasPrefix(prefix) {
                key.removeFirst(prefix.count)
                break
            }
            return key
        }
        func nameKey(_ podcast: DiscoveredPodcast) -> String {
            let title = podcast.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let author = podcast.author.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return title.isEmpty || author.isEmpty ? "" : "\(title)\u{1F}\(author)"
        }
        func hasArtwork(_ podcast: DiscoveredPodcast) -> Bool {
            PodcastService.normalizedArtworkURLString(podcast.artworkURL) != nil
        }

        var result: [DiscoveredPodcast] = []
        var indexByID: [Int: Int] = [:]
        var indexByFeed: [String: Int] = [:]
        var indexByName: [String: Int] = [:]
        for podcast in podcasts {
            let key = feedKey(podcast)
            let name = nameKey(podcast)
            let existing = indexByID[podcast.id]
                ?? (key.isEmpty ? nil : indexByFeed[key])
                ?? (name.isEmpty ? nil : indexByName[name])
            let index: Int
            if let existing {
                if !hasArtwork(result[existing]) && hasArtwork(podcast) { result[existing] = podcast }
                index = existing
            } else {
                index = result.count
                result.append(podcast)
            }
            indexByID[podcast.id] = index
            if !key.isEmpty { indexByFeed[key] = index }
            if !name.isEmpty { indexByName[name] = index }
        }
        return result
    }

    // MARK: - Private

    private func performSearch(_ query: String) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let results = try await discoveryService.search(query: query, clean: hideExplicit)
            guard !Task.isCancelled else { return }
            searchResults = Self.deduplicated(results)
        } catch is CancellationError {
            // Ignore — new search replaced this one
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    func reloadBrowseContent() async {
        searchTask?.cancel()

        async let categoriesTask: () = loadCategories(force: true)
        async let topChartsTask: () = loadTopCharts(force: true)
        async let trendingTask: () = loadTrending(force: true)
        _ = await (categoriesTask, topChartsTask, trendingTask)
        saveSnapshot()
    }

    private func trendingByLanguages(max maxCount: Int, category: String?) async -> [DiscoveredPodcast] {
        let languages = preferredLanguageCodes.isEmpty ? ["en"] : preferredLanguageCodes
        let perLangMax = Swift.max(1, Int(ceil(Double(maxCount) / Double(languages.count))))
        var resultsByLang = Array(repeating: [DiscoveredPodcast](), count: languages.count)

        var errors: [Error] = []

        await withTaskGroup(of: (Int, Result<[DiscoveredPodcast], Error>).self) { group in
            for (index, lang) in languages.enumerated() {
                group.addTask { [discoveryService] in
                    do {
                        let results = try await discoveryService.trending(
                            max: perLangMax,
                            category: category,
                            lang: lang
                        )
                        return (index, .success(results))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }

            for await (index, result) in group {
                switch result {
                case .success(let results):
                    resultsByLang[index] = results
                case .failure(let error):
                    errors.append(error)
                }
            }
        }

        var seenKeys = Set<String>()
        var merged: [DiscoveredPodcast] = []

        for results in resultsByLang {
            for podcast in results {
                let key = Self.uniqueKey(for: podcast)
                guard !key.isEmpty, !seenKeys.contains(key) else { continue }
                seenKeys.insert(key)
                merged.append(podcast)
                if merged.count >= maxCount {
                    return merged
                }
            }
        }

        if merged.isEmpty, let error = errors.first {
            let categoryLabel = category ?? "all"
            #if DEBUG
            print("⚠️ Failed to load trending for category \(categoryLabel): \(error.localizedDescription)")
            #endif
        }

        return merged
    }

    private func recomputeTopCategories() {
        topCategories = Self.rankCategories(
            categories: categories,
            activityByID: categoryActivityByID,
            contentDepthByName: Self.contentDepthByCategoryName(from: rankingSeedPodcasts),
            maxCount: Self.topCategoryLimit
        )
    }

    private func persistCategoryActivity() {
        let persisted = Dictionary(uniqueKeysWithValues: categoryActivityByID.map { (String($0.key), $0.value) })
        userDefaults.set(persisted, forKey: Self.categoryActivityStorageKey)
    }

    private static func loadCategoryActivity(from userDefaults: UserDefaults) -> [Int: Int] {
        guard let stored = userDefaults.dictionary(forKey: categoryActivityStorageKey) as? [String: Int] else {
            return [:]
        }

        var result: [Int: Int] = [:]
        for (key, value) in stored {
            guard let id = Int(key), value > 0 else { continue }
            result[id] = value
        }
        return result
    }

    private static func deduplicatedCategories(from categories: [PodcastCategory]) -> [PodcastCategory] {
        var seen = Set<Int>()
        return categories.filter { category in
            seen.insert(category.id).inserted
        }
    }

    static func chipCategories(topCategories: [PodcastCategory], selectedCategory: PodcastCategory?) -> [PodcastCategory] {
        guard let selectedCategory else { return topCategories }
        if topCategories.contains(where: { $0.id == selectedCategory.id }) {
            return topCategories
        }
        return [selectedCategory] + topCategories
    }

    /// Returns the subset of already-loaded trending podcasts that belong to the given category.
    /// Used to seed `CategoryPodcastListView` so it shows content immediately on push.
    func seedPodcasts(for category: PodcastCategory) -> [DiscoveredPodcast] {
        let normalizedTarget = Self.normalizeCategoryName(category.name)
        return trendingPodcasts.filter { podcast in
            guard let cats = podcast.categories else { return false }
            return cats.values.contains { Self.normalizeCategoryName($0) == normalizedTarget }
        }
    }

    static func rankCategories(
        categories: [PodcastCategory],
        activityByID: [Int: Int],
        contentDepthByName: [String: Int],
        maxCount: Int
    ) -> [PodcastCategory] {
        guard !categories.isEmpty, maxCount > 0 else { return [] }

        struct RankedCategory {
            let category: PodcastCategory
            let score: Int
            let activity: Int
            let depth: Int
            let editorial: Int
            let preferred: Bool
            let originalIndex: Int
        }

        let ranked = categories.enumerated().map { index, category -> RankedCategory in
            let activity = max(0, activityByID[category.id] ?? 0)
            let normalizedName = normalizeCategoryName(category.name)
            let depth = max(0, contentDepthByName[normalizedName] ?? 0)
            let editorial = max(0, editorialCategoryBoosts[normalizedName] ?? 0)
            let score = (activity * 4) + (depth * 2) + editorial
            let preferred = depth >= minimumDepthForPreferredCategory || activity > 0 || editorial > 0

            return RankedCategory(
                category: category,
                score: score,
                activity: activity,
                depth: depth,
                editorial: editorial,
                preferred: preferred,
                originalIndex: index
            )
        }

        let sorted = ranked.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.activity != rhs.activity { return lhs.activity > rhs.activity }
            if lhs.depth != rhs.depth { return lhs.depth > rhs.depth }
            if lhs.editorial != rhs.editorial { return lhs.editorial > rhs.editorial }
            return lhs.originalIndex < rhs.originalIndex
        }

        let preferred = sorted.filter(\.preferred)
        let fallback = sorted.filter { !$0.preferred }
        return Array((preferred + fallback).prefix(maxCount)).map(\.category)
    }

    static func contentDepthByCategoryName(from podcasts: [DiscoveredPodcast]) -> [String: Int] {
        var counts: [String: Int] = [:]

        for podcast in podcasts {
            guard let categories = podcast.categories, !categories.isEmpty else { continue }
            let normalizedNames = Set(categories.values.map(normalizeCategoryName).filter { !$0.isEmpty })
            for name in normalizedNames {
                counts[name, default: 0] += 1
            }
        }

        return counts
    }

    private static func normalizeCategoryName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func uniqueKey(for podcast: DiscoveredPodcast) -> String {
        if !podcast.feedURL.isEmpty {
            return podcast.feedURL
        }
        return String(podcast.id)
    }

    static func languageCodes(from preferredLanguages: [String]) -> [String] {
        var codes: [String] = []
        for identifier in preferredLanguages {
            let normalized = identifier.replacingOccurrences(of: "_", with: "-")
            let code = normalized.split(separator: "-").first.map { String($0).lowercased() } ?? ""
            guard !code.isEmpty else { continue }
            if !codes.contains(code) {
                codes.append(code)
            }
        }

        return codes.isEmpty ? ["en"] : codes
    }

    // MARK: - Snapshot Persistence

    private struct DiscoverSnapshot: Codable {
        let topChartPodcasts: [DiscoveredPodcast]
        let trendingPodcasts: [DiscoveredPodcast]
        let categories: [PodcastCategory]
        let topCategories: [PodcastCategory]
        var savedAt: Date?
    }

    private static var snapshotFileURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("discover-snapshot.json")
    }

    private static let snapshotStalenessInterval: TimeInterval = 24 * 60 * 60

    private func restoreSnapshot() {
        guard let data = try? Data(contentsOf: Self.snapshotFileURL) else { return }
        guard let snapshot = try? JSONDecoder().decode(DiscoverSnapshot.self, from: data) else { return }
        if topChartPodcasts.isEmpty { topChartPodcasts = snapshot.topChartPodcasts }
        if trendingPodcasts.isEmpty { trendingPodcasts = snapshot.trendingPodcasts }
        if categories.isEmpty { categories = snapshot.categories }
        if topCategories.isEmpty { topCategories = snapshot.topCategories }
        if let savedAt = snapshot.savedAt {
            snapshotIsStale = Date().timeIntervalSince(savedAt) > Self.snapshotStalenessInterval
        }
    }

    private func saveSnapshot() {
        let snapshot = DiscoverSnapshot(
            topChartPodcasts: topChartPodcasts,
            trendingPodcasts: trendingPodcasts,
            categories: categories,
            topCategories: topCategories,
            savedAt: Date()
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: Self.snapshotFileURL, options: .atomic)
        snapshotIsStale = false
    }
}
