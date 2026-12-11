//
//  StorytellerAPIClient.swift
//  Audara
//
//  Typed client for the Storyteller v2 API (ST-02). Behavior follows the live contract
//  in docs/validation/2026-09-24-storyteller-api-contract.md, including its quirks:
//  - a 404 from GET positions means "no position" OR "unknown book" — callers must
//    confirm the book exists before trusting it;
//  - POST positions to an unknown book returns 500;
//  - 409 means the server already holds a newer event;
//  - suffix byte ranges are unsupported, so only explicit ranges are ever sent.
//

import Foundation

enum StorytellerAPIError: Error, Equatable {
    case invalidServerURL
    /// 401: credentials missing, expired, or rejected.
    case unauthorized
    /// 403: the account lacks a permission (e.g. `bookDownload` for status changes).
    case forbidden
    case notFound(message: String?)
    /// 409 on a position write: the server has a newer event for this user and book.
    case conflict
    case rateLimited(retryAfter: TimeInterval?)
    case server(status: Int)
    case unexpectedStatus(Int)
    case transport(URLError.Code)
    case decoding(String)

    /// Worth retrying later without user action.
    var isTransient: Bool {
        switch self {
        case .rateLimited, .transport: return true
        case .server(let status): return status >= 500
        default: return false
        }
    }
}

/// Minimal HTTP seam so tests can replace the network.
protocol StorytellerHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// URLSession transport that refuses to carry credentials across origins on redirect.
final class StorytellerURLSessionTransport: NSObject, StorytellerHTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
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
        completionHandler(Self.redirect(request, from: task.currentRequest ?? task.originalRequest))
    }

    /// URLSession drops Authorization on every redirect. Carry it forward only when the hop
    /// stays on the server (e.g. `books/{id}/cover` → `images/{hash}`, which needs auth).
    static func redirect(_ request: URLRequest, from previous: URLRequest?) -> URLRequest {
        var redirected = request
        let auth = StorytellerAPIClient.sameOrigin(previous?.url, request.url)
            ? previous?.value(forHTTPHeaderField: "Authorization")
            : nil
        redirected.setValue(auth, forHTTPHeaderField: "Authorization")
        return redirected
    }
}

/// Result of a position write.
enum StorytellerPositionWriteResult: Equatable {
    case accepted
    /// The server already holds a newer event; drop the write, never retry with a new time.
    case superseded
}

final class StorytellerAPIClient: @unchecked Sendable {
    let baseURL: URL
    private let transport: StorytellerHTTPTransport
    private let tokenLock = NSLock()
    private var token: String?
    /// Called once when an authenticated request gets 401; returns a fresh token or throws.
    private let reauthenticate: (@Sendable () async throws -> String)?

    /// `serverURL` may include a base path (e.g. `https://host/storyteller`); it is preserved.
    init(
        serverURL: URL,
        token: String? = nil,
        transport: StorytellerHTTPTransport = StorytellerURLSessionTransport(),
        reauthenticate: (@Sendable () async throws -> String)? = nil
    ) throws {
        guard let scheme = serverURL.scheme?.lowercased(), ["http", "https"].contains(scheme),
              serverURL.host != nil else {
            throw StorytellerAPIError.invalidServerURL
        }
        var normalized = serverURL
        while normalized.path.hasSuffix("/") && normalized.path.count > 1 {
            normalized.deleteLastPathComponent()
        }
        self.baseURL = normalized
        self.transport = transport
        self.token = token
        self.reauthenticate = reauthenticate
    }

    var currentToken: String? {
        tokenLock.lock(); defer { tokenLock.unlock() }
        return token
    }

    func setToken(_ newToken: String?) {
        tokenLock.lock(); token = newToken; tokenLock.unlock()
    }

    // MARK: - Authentication

    /// `POST /api/v2/token` with form fields. Does not store the token; callers decide.
    func signIn(usernameOrEmail: String, password: String) async throws -> StorytellerTokenResponse {
        var request = URLRequest(url: url(["api", "v2", "token"]))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(["usernameOrEmail": usernameOrEmail, "password": password])
        let (data, response) = try await perform(request)
        try Self.check(response, data: data)
        return try Self.decode(StorytellerTokenResponse.self, from: data)
    }

    // MARK: - Account and server

    func currentUser() async throws -> StorytellerUser {
        try await getJSON(["api", "v2", "user"])
    }

    func serverDetails() async throws -> StorytellerServerDetails {
        try await getJSON(["api", "v2", "server", "details"])
    }

    func statuses() async throws -> [StorytellerStatus] {
        try await getJSON(["api", "v2", "statuses"])
    }

    // MARK: - Catalog

    /// The import picker needs the complete catalog to place Reading books ahead of
    /// every other book, including those beyond the first title-sorted page.
    func importableCatalog() async throws -> [StorytellerBook] {
        let raw: [StorytellerBook] = try await getJSON(["api", "v2", "books"])
        return raw.filter { $0.eligibility.isImportable }
    }

    /// One page of the catalog. No `mediaFilter` is sent: its categories are exclusive
    /// (`audiobook` means audio-only), so importability is decided locally.
    func books(offset: Int, limit: Int, search: String? = nil) async throws -> [StorytellerBook] {
        var query = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "orderBy", value: "title")
        ]
        if let search, !search.trimmingCharacters(in: .whitespaces).isEmpty {
            query.append(URLQueryItem(name: "search", value: search))
        }
        return try await getJSON(["api", "v2", "books"], query: query)
    }

    func book(id: String) async throws -> StorytellerBook {
        try await getJSON(["api", "v2", "books", id])
    }

    /// Small cover for visible picker rows. The endpoint is also used in Storyteller's
    /// listen manifests; a missing cover simply leaves the row's book placeholder.
    /// Prefers the audiobook cover and falls back to the book (ebook) cover, since many
    /// books carry only one of the two. The route redirects to `images/{hash}`, which needs auth.
    /// A `nil` size asks for the original image (its own proportions, not a resized square).
    func cover(bookID: String, size: Int? = 240) async throws -> Data? {
        for audio in [true, false] {
            var query = size.map { [URLQueryItem(name: "w", value: "\($0)"), URLQueryItem(name: "h", value: "\($0)")] } ?? []
            if audio { query.insert(URLQueryItem(name: "audio", value: "true"), at: 0) }
            let request = URLRequest(url: url(["api", "v2", "books", bookID, "cover"], query: query))
            let (data, response) = try await performAuthenticated(request)
            if response.statusCode == 404 { continue }
            try Self.check(response, data: data)
            return data
        }
        return nil
    }

    func listenManifest(bookID: String) async throws -> StorytellerListenManifest {
        try await getJSON(["api", "v2", "books", bookID, "listen", "manifest.json"])
    }

    // MARK: - Status

    func setStatus(bookID: String, statusUUID: String) async throws {
        var request = URLRequest(url: url(["api", "v2", "books", bookID, "status"]))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["status": statusUUID])
        let (data, response) = try await performAuthenticated(request)
        try Self.check(response, data: data)
    }

    // MARK: - Positions

    /// The stored position, or nil on 404. A 404 is also returned for an unknown book, so
    /// callers must confirm the book exists (`book(id:)`) before treating nil as "not started".
    func position(bookID: String) async throws -> StorytellerPosition? {
        let request = URLRequest(url: url(["api", "v2", "books", bookID, "positions"]))
        let (data, response) = try await performAuthenticated(request)
        if response.statusCode == 404 { return nil }
        try Self.check(response, data: data)
        return try Self.decode(StorytellerPosition.self, from: data)
    }

    func updatePosition(bookID: String, position: StorytellerPosition) async throws -> StorytellerPositionWriteResult {
        var request = URLRequest(url: url(["api", "v2", "books", bookID, "positions"]))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(position)
        let (data, response) = try await performAuthenticated(request)
        if response.statusCode == 409 { return .superseded }
        try Self.check(response, data: data)
        return .accepted
    }

    // MARK: - Downloads

    /// An authenticated request for a book file. Only explicit ranges are allowed
    /// (the server mishandles suffix ranges).
    func downloadRequest(
        bookID: String,
        format: StorytellerDownloadFormat,
        range: ClosedRange<Int64>? = nil,
        ifRange: String? = nil
    ) -> URLRequest {
        var request = URLRequest(
            url: url(["api", "v2", "books", bookID, "files"], query: [URLQueryItem(name: "format", value: format.rawValue)])
        )
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
            if let ifRange { request.setValue(ifRange, forHTTPHeaderField: "If-Range") }
        }
        if let token = currentToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// Reads an explicit byte range of a book file (used for readaloud SMIL extraction).
    /// Returns the bytes and the file's total size from `Content-Range`.
    func fileRange(bookID: String, format: StorytellerDownloadFormat, range: ClosedRange<Int64>) async throws -> (data: Data, totalSize: Int64?) {
        let request = downloadRequest(bookID: bookID, format: format, range: range)
        let (data, response) = try await performAuthenticated(request)
        guard response.statusCode == 206 || response.statusCode == 200 else {
            try Self.check(response, data: data)
            throw StorytellerAPIError.unexpectedStatus(response.statusCode)
        }
        let total = response.value(forHTTPHeaderField: "Content-Range")
            .flatMap { $0.split(separator: "/").last }
            .flatMap { Int64($0) }
        return (data, total)
    }

    // MARK: - Request plumbing

    func url(_ components: [String], query: [URLQueryItem] = []) -> URL {
        // Encode each component as one path segment: "/", "?" and "#" inside an ID must
        // never become separators.
        var segment = CharacterSet.urlPathAllowed
        segment.remove(charactersIn: "/?#;")
        guard var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return baseURL }
        let encoded = components.map { $0.addingPercentEncoding(withAllowedCharacters: segment) ?? $0 }
        let basePath = parts.percentEncodedPath.hasSuffix("/") ? String(parts.percentEncodedPath.dropLast()) : parts.percentEncodedPath
        parts.percentEncodedPath = basePath + "/" + encoded.joined(separator: "/")
        if !query.isEmpty { parts.queryItems = query }
        return parts.url ?? baseURL
    }

    private func getJSON<T: Decodable>(_ components: [String], query: [URLQueryItem] = []) async throws -> T {
        let request = URLRequest(url: url(components, query: query))
        let (data, response) = try await performAuthenticated(request)
        try Self.check(response, data: data)
        return try Self.decode(T.self, from: data)
    }

    private func performAuthenticated(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var authed = request
        if let token = currentToken {
            authed.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await perform(authed)
        guard response.statusCode == 401, let reauthenticate else { return (data, response) }

        // Sessions last 30 days with no refresh token: sign in again once, then retry once.
        let fresh = try await reauthenticate()
        setToken(fresh)
        var retried = request
        retried.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
        return try await perform(retried)
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as URLError {
            throw StorytellerAPIError.transport(error.code)
        }
    }

    static func check(_ response: HTTPURLResponse, data: Data) throws {
        switch response.statusCode {
        case 200..<300: return
        case 401: throw StorytellerAPIError.unauthorized
        case 403: throw StorytellerAPIError.forbidden
        case 404: throw StorytellerAPIError.notFound(message: message(in: data))
        case 409: throw StorytellerAPIError.conflict
        case 429: throw StorytellerAPIError.rateLimited(retryAfter: retryAfter(response))
        case 500..<600: throw StorytellerAPIError.server(status: response.statusCode)
        default: throw StorytellerAPIError.unexpectedStatus(response.statusCode)
        }
    }

    static func retryAfter(_ response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = TimeInterval(value) { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    static func sameOrigin(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return false }
        return a.scheme?.lowercased() == b.scheme?.lowercased()
            && a.host?.lowercased() == b.host?.lowercased()
            && (a.port ?? defaultPort(a)) == (b.port ?? defaultPort(b))
    }

    private static func defaultPort(_ url: URL) -> Int {
        url.scheme?.lowercased() == "https" ? 443 : 80
    }

    private static func message(in data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw StorytellerAPIError.decoding(String(describing: error))
        }
    }

    static func formBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields
            .sorted { $0.key < $1.key }
            .map { key, value in
                "\(key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
            }
            .joined(separator: "&")
            .data(using: .utf8) ?? Data()
    }
}

// MARK: - Catalog paging

/// One page of the remote catalog for the picker. `hasMore` reflects the raw server page,
/// since ebook-only entries are filtered out locally and can shrink a page.
struct StorytellerCatalogPage: Equatable {
    let books: [StorytellerBook]
    let nextOffset: Int
    let hasMore: Bool
}

extension StorytellerAPIClient {
    /// Importable books only (entries with usable audio), in title order. Listing never
    /// creates local rows or changes reading status.
    func importableBooks(offset: Int, limit: Int = 50, search: String? = nil) async throws -> StorytellerCatalogPage {
        let raw = try await books(offset: offset, limit: limit, search: search)
        return StorytellerCatalogPage(
            books: raw.filter { $0.eligibility.isImportable },
            nextOffset: offset + raw.count,
            hasMore: raw.count == limit
        )
    }
}
