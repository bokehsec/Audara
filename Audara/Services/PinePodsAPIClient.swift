//
//  PinePodsAPIClient.swift
//  Audara
//
//  Typed client for the PinePods 0.9.2 API. Every call under `/api/data` carries the API key
//  in an `Api-Key` header, except `stream`, which takes it as a query parameter and so yields
//  a URL that must never be logged or stored (`PinePodsRedactor`).
//

import Foundation

enum PinePodsAPIError: Error, Equatable {
    case invalidServerURL
    /// 401: the key is missing, revoked or wrong.
    case unauthorized
    /// 403: the key belongs to a different user than `user_id`.
    case forbidden
    case notFound
    /// 5xx, including 503 when the AI service is unavailable.
    case serverUnavailable(status: Int)
    case unexpectedStatus(Int)
    case transport(URLError.Code)
    case decoding(String)

    /// Worth retrying later without user action.
    var isTransient: Bool {
        switch self {
        case .transport, .serverUnavailable: return true
        default: return false
        }
    }

    var isAuthentication: Bool { self == .unauthorized || self == .forbidden }
}

/// Minimal HTTP seam so tests can replace the network.
protocol PinePodsHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// URLSession transport that never carries the API key to a different origin on redirect.
final class PinePodsURLSessionTransport: NSObject, PinePodsHTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private lazy var session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    private let configuration: URLSessionConfiguration

    init(timeout: TimeInterval = 30) {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        self.configuration = configuration
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        if !StorytellerAPIClient.sameOrigin(task.currentRequest?.url ?? task.originalRequest?.url, request.url) {
            redirected.setValue(nil, forHTTPHeaderField: "Api-Key")
        }
        completionHandler(redirected)
    }
}

/// Keeps API keys out of logs. Applies to any text that may contain a stream URL or header.
enum PinePodsRedactor {
    static func redact(_ text: String) -> String {
        var result = text
        let patterns = [
            "(?i)(api_key=)[^&\\s\"')]+",
            "(?i)(api-key:\\s*)[^\\s,\"')]+"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1<redacted>")
        }
        return result
    }

    static func redact(_ url: URL) -> String { redact(url.absoluteString) }
}

enum PinePodsEpisodeFilter: String {
    case all
    case completed
    case inProgress = "in_progress"
}

final class PinePodsAPIClient: @unchecked Sendable {
    let baseURL: URL
    private let apiKey: String?
    private let transport: PinePodsHTTPTransport
    private let lock = NSLock()
    private var cachedUserID: Int?

    init(
        serverURL: URL,
        apiKey: String? = nil,
        userID: Int? = nil,
        transport: PinePodsHTTPTransport = PinePodsURLSessionTransport()
    ) throws {
        guard let scheme = serverURL.scheme?.lowercased(), ["http", "https"].contains(scheme),
              serverURL.host != nil else {
            throw PinePodsAPIError.invalidServerURL
        }
        var normalized = serverURL
        while normalized.path.hasSuffix("/") && normalized.path.count > 1 {
            normalized.deleteLastPathComponent()
        }
        self.baseURL = normalized
        self.apiKey = apiKey
        self.cachedUserID = userID
        self.transport = transport
    }

    var userID: Int? {
        lock.lock(); defer { lock.unlock() }
        return cachedUserID
    }

    private func requireUserID() throws -> Int {
        guard let userID else { throw PinePodsAPIError.unauthorized }
        return userID
    }

    // MARK: - Account

    /// `GET /api/pinepods_check` (no key). False when the server answers but is not PinePods.
    func pinepodsCheck() async throws -> Bool {
        let request = URLRequest(url: url(["api", "pinepods_check"]))
        let (data, response) = try await perform(request)
        try Self.check(response)
        guard let decoded = try? JSONDecoder().decode(PinePodsCheckResponse.self, from: data) else { return false }
        return decoded.pinepodsInstance == true
    }

    /// The user ID the key belongs to. Remembered for later calls.
    func getUser() async throws -> Int {
        let user: PinePodsUserResponse = try await getJSON(apiURL(["get_user"]))
        lock.lock(); cachedUserID = user.retrievedID; lock.unlock()
        return user.retrievedID
    }

    // MARK: - Library

    func returnPods() async throws -> [PinePodsPodcast] {
        let id = try requireUserID()
        let response: PinePodsPodcastsResponse = try await getJSON(apiURL(["return_pods", String(id)]))
        return response.pods
    }

    func podcastEpisodes(
        podcastID: Int64,
        limit: Int = 100,
        offset: Int = 0,
        filter: PinePodsEpisodeFilter = .all,
        search: String? = nil
    ) async throws -> PinePodsEpisodesPage {
        let id = try requireUserID()
        var query = [
            URLQueryItem(name: "user_id", value: String(id)),
            URLQueryItem(name: "podcast_id", value: String(podcastID)),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "filter", value: filter.rawValue)
        ]
        if let search, !search.trimmingCharacters(in: .whitespaces).isEmpty {
            query.append(URLQueryItem(name: "search", value: search))
        }
        return try await getJSON(apiURL(["podcast_episodes"], query: query))
    }

    /// The server's ID for an episode by exact audio URL. Nil when the server does not know it.
    func episodeID(forAudioURL audioURL: String) async throws -> Int64? {
        let id = try requireUserID()
        let query = [
            URLQueryItem(name: "episode_url", value: audioURL),
            URLQueryItem(name: "user_id", value: String(id))
        ]
        let request = authorized(URLRequest(url: apiURL(["get_episode_id_ep_name"], query: query)))
        let (body, response) = try await perform(request)
        if response.statusCode == 404 { return nil }
        try Self.check(response)
        let text = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let value = Int64(text), value > 0 else { return nil }
        return value
    }

    /// Recently listened episodes with the time of each listen (`listendate`).
    func userHistory() async throws -> [PinePodsEpisodeRecord] {
        let id = try requireUserID()
        let response: PinePodsHistoryResponse = try await getJSON(apiURL(["user_history", String(id)]))
        return response.data
    }

    func episodeMetadata(episodeID: Int64) async throws -> PinePodsEpisodeRecord {
        let id = try requireUserID()
        let response: PinePodsEpisodeMetadataResponse = try await postJSON(
            apiURL(["get_episode_metadata"]),
            body: ["episode_id": episodeID, "user_id": id]
        )
        return response.episode
    }

    // MARK: - Progress

    func recordListenDuration(episodeID: Int64, seconds: Double, episodeDuration: Double? = nil) async throws {
        let id = try requireUserID()
        var body: [String: Any] = [
            "episode_id": episodeID, "user_id": id,
            "listen_duration": max(0, seconds), "is_youtube": false
        ]
        if let episodeDuration, episodeDuration >= 1 { body["episode_duration"] = episodeDuration }
        try await postVoid(apiURL(["record_listen_duration"]), body: body)
    }

    func markEpisodeCompleted(episodeID: Int64) async throws {
        let id = try requireUserID()
        try await postVoid(apiURL(["mark_episode_completed"]),
                           body: ["episode_id": episodeID, "user_id": id, "is_youtube": false])
    }

    func markEpisodeUncompleted(episodeID: Int64) async throws {
        let id = try requireUserID()
        try await postVoid(apiURL(["mark_episode_uncompleted"]),
                           body: ["episode_id": episodeID, "user_id": id, "is_youtube": false])
    }

    // MARK: - Ad skipping (PP-2)

    func aiStatus() async throws -> PinePodsAIStatus {
        try await getJSON(apiURL(["ai_status"]))
    }

    func episodeSkipSegments(episodeID: Int64) async throws -> PinePodsSkipSegments {
        let id = try requireUserID()
        let query = [
            URLQueryItem(name: "episode_id", value: String(episodeID)),
            URLQueryItem(name: "user_id", value: String(id))
        ]
        return try await getJSON(apiURL(["episode_skip_segments"], query: query))
    }

    /// Asks the server to analyse an episode (an asynchronous job; 503 when AI is unavailable).
    func detectAds(episodeID: Int64, downloadFirst: Bool, force: Bool = false) async throws {
        let id = try requireUserID()
        try await postVoid(
            apiURL(["detect_ads"]),
            body: ["episode_id": episodeID, "user_id": id, "force": force, "download_first": downloadFirst]
        )
    }

    /// URL of the server's downloaded copy of an episode. **Contains the API key**: hand it
    /// straight to the player; never log or store it. Nil when the client has no key or user.
    func streamURL(episodeID: Int64) -> URL? {
        guard let apiKey, let userID else { return nil }
        return url(["api", "data", "stream", String(episodeID)],
                   query: [URLQueryItem(name: "api_key", value: apiKey),
                           URLQueryItem(name: "user_id", value: String(userID))])
    }

    // MARK: - Request plumbing

    private func apiURL(_ components: [String], query: [URLQueryItem] = []) -> URL {
        url(["api", "data"] + components, query: query)
    }

    func url(_ components: [String], query: [URLQueryItem] = []) -> URL {
        var segment = CharacterSet.urlPathAllowed
        segment.remove(charactersIn: "/?#;")
        guard var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return baseURL }
        let encoded = components.map { $0.addingPercentEncoding(withAllowedCharacters: segment) ?? $0 }
        let basePath = parts.percentEncodedPath.hasSuffix("/") ? String(parts.percentEncodedPath.dropLast()) : parts.percentEncodedPath
        parts.percentEncodedPath = basePath + "/" + encoded.joined(separator: "/")
        if !query.isEmpty {
            // URLComponents leaves "+", "&" and "=" alone in values; encode them explicitly so
            // audio URLs and search text survive intact.
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "+&=#")
            parts.percentEncodedQuery = query.map { item in
                let name = item.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? item.name
                let value = (item.value ?? "").addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
                return "\(name)=\(value)"
            }.joined(separator: "&")
        }
        return parts.url ?? baseURL
    }

    private func authorized(_ request: URLRequest) -> URLRequest {
        var request = request
        if let apiKey { request.setValue(apiKey, forHTTPHeaderField: "Api-Key") }
        return request
    }

    private func getJSON<T: Decodable>(_ url: URL) async throws -> T {
        let (body, response) = try await perform(authorized(URLRequest(url: url)))
        try Self.check(response)
        return try Self.decode(T.self, from: body)
    }

    private func postJSON<T: Decodable>(_ url: URL, body: [String: Any]) async throws -> T {
        let (data, response) = try await perform(try postRequest(url, body: body))
        try Self.check(response)
        return try Self.decode(T.self, from: data)
    }

    private func postVoid(_ url: URL, body: [String: Any]) async throws {
        let (_, response) = try await perform(try postRequest(url, body: body))
        try Self.check(response)
    }

    private func postRequest(_ url: URL, body: [String: Any]) throws -> URLRequest {
        var request = authorized(URLRequest(url: url))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as URLError {
            throw PinePodsAPIError.transport(error.code)
        }
    }

    static func check(_ response: HTTPURLResponse) throws {
        switch response.statusCode {
        case 200..<300: return
        case 401: throw PinePodsAPIError.unauthorized
        case 403: throw PinePodsAPIError.forbidden
        case 404: throw PinePodsAPIError.notFound
        case 500..<600: throw PinePodsAPIError.serverUnavailable(status: response.statusCode)
        default: throw PinePodsAPIError.unexpectedStatus(response.statusCode)
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw PinePodsAPIError.decoding(PinePodsRedactor.redact(String(describing: error)))
        }
    }
}
