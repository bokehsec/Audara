//
//  PodcastDiscoveryService.swift
//  Audara
//
//  Created on 2026-02-07.
//
//  Service for discovering podcasts via PodcastIndex API with iTunes fallback
//

import Foundation
import CryptoKit

// MARK: - Data Models

struct DiscoveredPodcast: Identifiable, Codable, Hashable {
    static func == (lhs: DiscoveredPodcast, rhs: DiscoveredPodcast) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    let id: Int
    let title: String
    let author: String
    let description: String
    let artworkURL: String?
    let feedURL: String
    let categories: [String: String]?
    let lastUpdateTime: Int?

    enum CodingKeys: String, CodingKey {
        case id, title, author, description, artwork, image, url, categories, lastUpdateTime
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "Unknown"
        author = try container.decodeIfPresent(String.self, forKey: .author) ?? ""
        description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
        artworkURL = try container.decodeIfPresent(String.self, forKey: .artwork)
            ?? container.decodeIfPresent(String.self, forKey: .image)
        feedURL = try container.decode(String.self, forKey: .url)
        categories = try container.decodeIfPresent([String: String].self, forKey: .categories)
        lastUpdateTime = try container.decodeIfPresent(Int.self, forKey: .lastUpdateTime)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(author, forKey: .author)
        try container.encode(description, forKey: .description)
        try container.encodeIfPresent(artworkURL, forKey: .artwork)
        try container.encode(feedURL, forKey: .url)
        try container.encodeIfPresent(categories, forKey: .categories)
        try container.encodeIfPresent(lastUpdateTime, forKey: .lastUpdateTime)
    }

    // Manual init for iTunes fallback
    init(id: Int, title: String, author: String, description: String, artworkURL: String?, feedURL: String, categories: [String: String]?, lastUpdateTime: Int?) {
        self.id = id
        self.title = title
        self.author = author
        self.description = description
        self.artworkURL = artworkURL
        self.feedURL = feedURL
        self.categories = categories
        self.lastUpdateTime = lastUpdateTime
    }
}

struct PodcastCategory: Identifiable, Codable, Hashable {
    let id: Int
    let name: String
}

// MARK: - Protocol

protocol PodcastDiscoveryProviding {
    func search(query: String, clean: Bool) async throws -> [DiscoveredPodcast]
    func trending(max: Int, category: String?, lang: String?) async throws -> [DiscoveredPodcast]
    func topCharts(country: String, limit: Int) async throws -> [DiscoveredPodcast]
    func topCharts(country: String, categoryName: String, limit: Int) async throws -> [DiscoveredPodcast]
    func categories() async throws -> [PodcastCategory]
}

// MARK: - API Response Types

private struct PodcastIndexSearchResponse: Codable {
    let feeds: [DiscoveredPodcast]
    let count: Int?
    let status: String?
}

private struct PodcastIndexCategoriesResponse: Codable {
    let feeds: [PodcastCategory]
}

private struct ITunesSearchResponse: Codable {
    let results: [ITunesResult]
}

private struct ITunesResult: Codable {
    let trackId: Int
    let trackName: String?
    let artistName: String?
    let artworkUrl100: String?
    let artworkUrl600: String?
    let feedUrl: String?
    let collectionName: String?
}

// Apple Top Charts RSS response models (itunes.apple.com/{country}/rss/toppodcasts)
private struct AppleRSSTopChartsResponse: Codable {
    let feed: AppleRSSFeed
}

private struct AppleRSSFeed: Codable {
    let entry: [AppleRSSEntry]?
}

private struct AppleRSSEntry: Codable {
    let imName: AppleRSSLabel
    let imImage: [AppleRSSImage]
    let imArtist: AppleRSSLabel?
    let id: AppleRSSId

    enum CodingKeys: String, CodingKey {
        case imName = "im:name"
        case imImage = "im:image"
        case imArtist = "im:artist"
        case id
    }

    var podcastId: String? {
        id.attributes?["im:id"]
    }

    var largestImage: String? {
        imImage.last?.label
    }
}

private struct AppleRSSLabel: Codable {
    let label: String?
}

private struct AppleRSSImage: Codable {
    let label: String?
}

private struct AppleRSSId: Codable {
    let attributes: [String: String]?
}


// MARK: - Cache

private struct CachedResult<T> {
    let data: T
    let timestamp: Date

    func isValid(ttl: TimeInterval) -> Bool {
        Date().timeIntervalSince(timestamp) < ttl
    }
}

// MARK: - Errors

enum DiscoveryError: LocalizedError {
    case networkError(Error)
    case apiError(statusCode: Int, message: String)
    case rateLimited
    case noResults
    case invalidResponse
    case malformedURL(String)

    var errorDescription: String? {
        switch self {
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .apiError(let code, let message):
            return "API error (\(code)): \(message)"
        case .rateLimited:
            return "Too many requests. Please try again in a moment."
        case .noResults:
            return "No podcasts found"
        case .invalidResponse:
            return "Invalid response from server"
        case .malformedURL(let url):
            return "Invalid URL: \(url)"
        }
    }
}

// MARK: - Service

@MainActor
final class PodcastDiscoveryService: PodcastDiscoveryProviding {
    static let shared = PodcastDiscoveryService()

    private let session: URLSession
    private let apiKey: String
    private let apiSecret: String
    private let baseURL = "https://api.podcastindex.org/api/1.0"

    // In-memory cache
    private var cache: [String: CachedResult<Any>] = [:]
    private let searchTTL: TimeInterval = 300      // 5 minutes
    private let trendingTTL: TimeInterval = 3600   // 1 hour
    private let categoriesTTL: TimeInterval = 86400 // 24 hours
    private static let appleTopGenreIDsByCategoryName: [String: Int] = [
        "arts": 1301,
        "business": 1321,
        "comedy": 1303,
        "education": 1304,
        "fiction": 1483,
        "government": 1511,
        "health & fitness": 1512,
        "history": 1487,
        "kids & family": 1305,
        "leisure": 1502,
        "music": 1310,
        "news": 1489,
        "religion & spirituality": 1314,
        "science": 1533,
        "society & culture": 1324,
        "sports": 1545,
        "technology": 1318,
        "true crime": 1488,
        "tv & film": 1309
    ]

    private init() {
        let info = Bundle.main.infoDictionary
        apiKey = info?["PODCAST_INDEX_API_KEY"] as? String ?? ""
        apiSecret = info?["PODCAST_INDEX_API_SECRET"] as? String ?? ""

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config)
    }

    // MARK: - Public API

    func search(query: String, clean: Bool = false) async throws -> [DiscoveredPodcast] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let cacheKey = "search:\(trimmed.lowercased()):\(clean)"
        if let cached = cache[cacheKey],
           let results = cached.data as? [DiscoveredPodcast],
           cached.isValid(ttl: searchTTL) {
            return results
        }

        do {
            let results = try await podcastIndexSearch(query: trimmed, clean: clean)
            cache[cacheKey] = CachedResult(data: results as Any, timestamp: Date())
            return results
        } catch {
            // Fallback to iTunes on PodcastIndex failure
            #if DEBUG
            print("⚠️ PodcastIndex search failed, trying iTunes: \(error.localizedDescription)")
            #endif
            let results = try await iTunesSearch(query: trimmed)
            cache[cacheKey] = CachedResult(data: results as Any, timestamp: Date())
            return results
        }
    }

    func trending(max: Int = 50, category: String? = nil, lang: String? = nil) async throws -> [DiscoveredPodcast] {
        let cacheKey = "trending:\(category ?? "all"):\(lang ?? "any")"
        if let cached = cache[cacheKey],
           let results = cached.data as? [DiscoveredPodcast],
           cached.isValid(ttl: trendingTTL) {
            return results
        }

        let results = try await podcastIndexTrending(max: max, category: category, lang: lang)
        cache[cacheKey] = CachedResult(data: results as Any, timestamp: Date())
        return results
    }

    func topCharts(country: String = "us", limit: Int = 25) async throws -> [DiscoveredPodcast] {
        let cacheKey = "topcharts:\(country)"
        if let cached = cache[cacheKey],
           let results = cached.data as? [DiscoveredPodcast],
           cached.isValid(ttl: trendingTTL) {
            return results
        }

        let results = try await appleTopCharts(country: country, limit: limit)
        cache[cacheKey] = CachedResult(data: results as Any, timestamp: Date())
        return results
    }

    func topCharts(country: String = "us", categoryName: String, limit: Int = 25) async throws -> [DiscoveredPodcast] {
        guard let genreID = Self.appleTopGenreID(for: categoryName) else {
            return try await trending(max: limit, category: categoryName, lang: nil)
        }

        let cacheKey = "topcharts:\(country):genre:\(genreID)"
        if let cached = cache[cacheKey],
           let results = cached.data as? [DiscoveredPodcast],
           cached.isValid(ttl: trendingTTL) {
            return results
        }

        let results = try await appleTopCharts(country: country, genreID: genreID, limit: limit)
        cache[cacheKey] = CachedResult(data: results as Any, timestamp: Date())
        return results
    }

    func recentFeeds(lang: String = "en", max: Int = 25) async throws -> [DiscoveredPodcast] {
        let cacheKey = "recent:\(lang)"
        if let cached = cache[cacheKey],
           let results = cached.data as? [DiscoveredPodcast],
           cached.isValid(ttl: trendingTTL) {
            return results
        }

        let results = try await podcastIndexRecentFeeds(lang: lang, max: max)
        cache[cacheKey] = CachedResult(data: results as Any, timestamp: Date())
        return results
    }

    func categories() async throws -> [PodcastCategory] {
        let cacheKey = "categories"
        if let cached = cache[cacheKey],
           let results = cached.data as? [PodcastCategory],
           cached.isValid(ttl: categoriesTTL) {
            return results
        }

        let results = try await podcastIndexCategories()
        cache[cacheKey] = CachedResult(data: results as Any, timestamp: Date())
        return results
    }

    // MARK: - PodcastIndex API

    private func podcastIndexSearch(query: String, clean: Bool = false) async throws -> [DiscoveredPodcast] {
        guard var components = URLComponents(string: "\(baseURL)/search/byterm") else {
            throw DiscoveryError.malformedURL("\(baseURL)/search/byterm")
        }
        var queryItems: [URLQueryItem] = [URLQueryItem(name: "q", value: query)]
        if clean {
            queryItems.append(URLQueryItem(name: "clean", value: nil))
        }
        components.queryItems = queryItems
        guard let url = components.url else {
            throw DiscoveryError.malformedURL(components.description)
        }
        let data = try await authenticatedRequest(url: url)
        let response = try JSONDecoder().decode(PodcastIndexSearchResponse.self, from: data)
        return response.feeds
    }

    private func podcastIndexTrending(max: Int, category: String? = nil, lang: String? = nil) async throws -> [DiscoveredPodcast] {
        var urlString = "\(baseURL)/podcasts/trending?max=\(max)"
        if let category, let encoded = category.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            urlString += "&cat=\(encoded)"
        }
        if let lang {
            urlString += "&lang=\(lang)"
        }
        guard let url = URL(string: urlString) else {
            throw DiscoveryError.malformedURL(urlString)
        }
        let data = try await authenticatedRequest(url: url)
        let response = try JSONDecoder().decode(PodcastIndexSearchResponse.self, from: data)
        return response.feeds
    }

    private func podcastIndexRecentFeeds(lang: String, max: Int) async throws -> [DiscoveredPodcast] {
        let urlString = "\(baseURL)/recent/feeds?lang=\(lang)&max=\(max)"
        guard let url = URL(string: urlString) else {
            throw DiscoveryError.malformedURL(urlString)
        }
        let data = try await authenticatedRequest(url: url)
        let response = try JSONDecoder().decode(PodcastIndexSearchResponse.self, from: data)
        return response.feeds
    }

    private func appleTopCharts(country: String, genreID: Int? = nil, limit: Int) async throws -> [DiscoveredPodcast] {
        // Step 1: Fetch top charts list (has names/artwork/IDs but no feed URLs)
        var rssURLString = "https://itunes.apple.com/\(country)/rss/toppodcasts/limit=\(limit)"
        if let genreID {
            rssURLString += "/genre=\(genreID)"
        }
        rssURLString += "/json"
        guard let rssURL = URL(string: rssURLString) else {
            throw DiscoveryError.malformedURL(rssURLString)
        }

        let (rssData, rssResponse) = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
            Task.detached {
                do {
                    let result = try await self.session.data(for: URLRequest(url: rssURL))
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        guard let httpResponse = rssResponse as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw DiscoveryError.invalidResponse
        }

        let chartsResponse = try JSONDecoder().decode(AppleRSSTopChartsResponse.self, from: rssData)
        guard let entries = chartsResponse.feed.entry, !entries.isEmpty else {
            return []
        }

        // Step 2: Batch-resolve feed URLs via iTunes lookup API
        let ids = entries.compactMap { $0.podcastId }
        let feedURLsByID = try await batchLookupFeedURLs(ids: ids)

        // Step 3: Combine into DiscoveredPodcast array, preserving chart order
        return entries.compactMap { entry in
            guard let podcastId = entry.podcastId, let idInt = Int(podcastId) else { return nil }
            let feedURL = feedURLsByID[podcastId] ?? ""
            guard !feedURL.isEmpty else { return nil }
            return DiscoveredPodcast(
                id: idInt,
                title: entry.imName.label ?? "Unknown",
                author: entry.imArtist?.label ?? "",
                description: "",
                artworkURL: entry.largestImage,
                feedURL: feedURL,
                categories: nil,
                lastUpdateTime: nil
            )
        }
    }

    private static func appleTopGenreID(for categoryName: String) -> Int? {
        let normalized = categoryName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return appleTopGenreIDsByCategoryName[normalized]
    }

    /// Batch-resolve feed URLs from Apple podcast IDs using iTunes lookup API.
    private func batchLookupFeedURLs(ids: [String]) async throws -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        let joined = ids.joined(separator: ",")
        let lookupURLString = "https://itunes.apple.com/lookup?id=\(joined)&entity=podcast"
        guard let lookupURL = URL(string: lookupURLString) else {
            throw DiscoveryError.malformedURL(lookupURLString)
        }

        let (data, response) = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
            Task.detached {
                do {
                    let result = try await self.session.data(for: URLRequest(url: lookupURL))
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            return [:]
        }

        let lookupResponse = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
        var result: [String: String] = [:]
        for item in lookupResponse.results {
            if let feedUrl = item.feedUrl, !feedUrl.isEmpty {
                result[String(item.trackId)] = feedUrl
            }
        }
        return result
    }

    private func podcastIndexCategories() async throws -> [PodcastCategory] {
        let urlString = "\(baseURL)/categories/list"
        guard let url = URL(string: urlString) else {
            throw DiscoveryError.malformedURL(urlString)
        }
        let data = try await authenticatedRequest(url: url)
        let response = try JSONDecoder().decode(PodcastIndexCategoriesResponse.self, from: data)
        return response.feeds
    }

    private func authenticatedRequest(url: URL, retryCount: Int = 0) async throws -> Data {
        var request = URLRequest(url: url)
        let headers = authHeaders()
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
            Task.detached {
                do {
                    let result = try await self.session.data(for: request)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw DiscoveryError.invalidResponse
        }

        if httpResponse.statusCode == 429 {
            // Exponential backoff: 1s, 2s, 4s — max 3 retries
            if retryCount < 3 {
                let delay = pow(2.0, Double(retryCount))
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                return try await authenticatedRequest(url: url, retryCount: retryCount + 1)
            }
            throw DiscoveryError.rateLimited
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw DiscoveryError.apiError(statusCode: httpResponse.statusCode, message: body)
        }

        return data
    }

    private func authHeaders() -> [String: String] {
        guard !apiKey.isEmpty, !apiSecret.isEmpty else {
            // Credentials not configured — podcast discovery will fail gracefully
            return [:]
        }
        let timestamp = String(Int(Date().timeIntervalSince1970))
        let hashInput = apiKey + apiSecret + timestamp
        let hash = Insecure.SHA1.hash(data: Data(hashInput.utf8))
        let authorization = hash.map { String(format: "%02x", $0) }.joined()

        return [
            "X-Auth-Key": apiKey,
            "X-Auth-Date": timestamp,
            "Authorization": authorization,
            "User-Agent": "Audara/1.0"
        ]
    }

    // MARK: - iTunes Fallback

    private func iTunesSearch(query: String) async throws -> [DiscoveredPodcast] {
        guard var components = URLComponents(string: "https://itunes.apple.com/search") else {
            throw DiscoveryError.malformedURL("https://itunes.apple.com/search")
        }
        components.queryItems = [
            URLQueryItem(name: "term", value: query),
            URLQueryItem(name: "media", value: "podcast"),
            URLQueryItem(name: "limit", value: "50")
        ]
        guard let url = components.url else {
            throw DiscoveryError.malformedURL(components.description)
        }

        let (data, response) = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
            Task.detached {
                do {
                    let result = try await self.session.data(for: URLRequest(url: url))
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw DiscoveryError.invalidResponse
        }

        let iTunesResponse = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)

        // Filter out results without feedUrl and map to DiscoveredPodcast
        return iTunesResponse.results.compactMap { result in
            guard let feedUrl = result.feedUrl, !feedUrl.isEmpty else { return nil }
            return DiscoveredPodcast(
                id: result.trackId,
                title: result.trackName ?? result.collectionName ?? "Unknown",
                author: result.artistName ?? "",
                description: "",
                artworkURL: result.artworkUrl600 ?? result.artworkUrl100,
                feedURL: feedUrl,
                categories: nil,
                lastUpdateTime: nil
            )
        }
    }
}
