import XCTest
@testable import Audara

/// ST-02 contract tests: decoding of recorded live responses, request construction, and
/// the server quirks recorded in docs/validation/2026-09-24-storyteller-api-contract.md.
final class StorytellerAPIClientTests: XCTestCase {

    // MARK: - Test doubles

    final class StubTransport: StorytellerHTTPTransport, @unchecked Sendable {
        struct Reply { let status: Int; let body: Data; var headers: [String: String] = [:] }
        private let lock = NSLock()
        private var replies: [(match: (URLRequest) -> Bool, reply: Reply)] = []
        private(set) var requests: [URLRequest] = []

        func on(_ method: String = "GET", path suffix: String, status: Int = 200, body: Data = Data(), headers: [String: String] = [:]) {
            lock.lock(); defer { lock.unlock() }
            replies.append(({ req in
                (req.httpMethod ?? "GET") == method && (req.url?.path.hasSuffix(suffix) ?? false)
            }, Reply(status: status, body: body, headers: headers)))
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            lock.lock(); defer { lock.unlock() }
            requests.append(request)
            guard let index = replies.firstIndex(where: { $0.match(request) }) else {
                throw URLError(.cannotFindHost)
            }
            let reply = replies.remove(at: index).reply
            let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
            return (reply.body, response)
        }
    }

    final class MemorySecrets: StorytellerSecretStore {
        var values: [String: String] = [:]
        func read(_ key: String) throws -> String? { values[key] }
        func write(_ value: String, for key: String) throws { values[key] = value }
        func delete(_ key: String) throws { values[key] = nil }
    }

    // MARK: - Fixtures

    private func fixture(_ name: String) throws -> Data {
        let bundle = Bundle(for: Self.self)
        if let url = bundle.url(forResource: name, withExtension: nil) { return try Data(contentsOf: url) }
        let root = try XCTUnwrap(bundle.resourceURL)
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            if url.lastPathComponent == name { return try Data(contentsOf: url) }
        }
        throw XCTSkip("fixture \(name) not bundled")
    }

    private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private let server = URL(string: "http://192.168.1.50:8001")!

    // MARK: - Decoding recorded responses

    func testStatusesDecodeIncludingCustomDefault() throws {
        let statuses = try JSONDecoder().decode([StorytellerStatus].self, from: fixture("statuses.json"))
        XCTAssertEqual(statuses.first { $0.name == StorytellerStatus.readingName }?.uuid, "97558775-c9fe-4cc8-ba24-fc2b4325cd7a")
        XCTAssertEqual(statuses.first { $0.isDefault == true }?.name, "Downloads")
    }

    func testUserPermissions() throws {
        let user = try JSONDecoder().decode(StorytellerUser.self, from: fixture("user.redacted.json"))
        XCTAssertTrue(user.missingPermissions.isEmpty)
    }

    func testCatalogEligibilityFromLiveEntries() throws {
        struct Wrapper: Decodable { let entries: [StorytellerBook] }
        let books = try JSONDecoder().decode(Wrapper.self, from: fixture("catalog-entries.trimmed.json")).entries
        let byTitle = Dictionary(uniqueKeysWithValues: books.map { ($0.title, $0) })

        XCTAssertEqual(byTitle["Hatchet"]?.eligibility, .readaloud)
        XCTAssertEqual(byTitle["Hatchet"]?.audiobook?.fileCount, 3)
        XCTAssertEqual(byTitle["Hatchet"]?.position?.locator.locations?.fragments, ["id121-s34"])
        XCTAssertEqual(byTitle["Hatchet"]?.position?.timestamp, 1_787_156_691_182)
        XCTAssertEqual(byTitle["3.5 - The Churn"]?.eligibility, .audiobook)
        XCTAssertEqual(byTitle["3.5 - The Churn"]?.audiobook?.fileCount, 1)
        XCTAssertEqual(byTitle["Achebe, Chinua - Things Fall Apart"]?.eligibility, .ineligible(.audioUnprocessed))
        XCTAssertEqual(byTitle["Regime Change"]?.eligibility, .ineligible(.ebookOnly))
        XCTAssertNil(byTitle["Regime Change"]?.position?.locator.timeFragmentSeconds)
    }

    func testListenManifestsDecode() throws {
        let hatchet = try JSONDecoder().decode(StorytellerListenManifest.self, from: fixture("listen-manifest.hatchet-multifile.json"))
        XCTAssertEqual(hatchet.readingOrder.map(\.href), ["Hatchet-Part01.mp3", "Hatchet-Part02.mp3", "Hatchet-Part03.mp3"])
        XCTAssertEqual(hatchet.totalDuration, 13_338.954006, accuracy: 0.001)

        let churn = try JSONDecoder().decode(StorytellerListenManifest.self, from: fixture("listen-manifest.churn-single-m4b-chaptered.json"))
        XCTAssertEqual(churn.readingOrder.count, 4)
        XCTAssertEqual(churn.readingOrder.first?.href, "00000-00001.mp3")
    }

    func testAudioLocatorTimeFragment() {
        let locator = StorytellerLocator(href: "Track 1.mp3", type: "audio/mpeg", title: nil,
                                         locations: .init(fragments: ["t=1089.28333325"], progression: 0.63, totalProgression: 0.25))
        XCTAssertEqual(locator.timeFragmentSeconds ?? 0, 1089.28333325, accuracy: 0.0001)
    }

    // MARK: - Request construction

    func testBasePathIsPreservedAndIDsAreEncoded() throws {
        let client = try StorytellerAPIClient(serverURL: URL(string: "https://example.com/storyteller/")!, transport: StubTransport())
        let url = client.url(["api", "v2", "books", "a b/c?d", "positions"])
        XCTAssertEqual(url.absoluteString, "https://example.com/storyteller/api/v2/books/a%20b%2Fc%3Fd/positions")
    }

    func testRejectsNonHTTPServerURL() {
        XCTAssertThrowsError(try StorytellerAPIClient(serverURL: URL(string: "ftp://host")!, transport: StubTransport()))
    }

    func testSignInSendsEncodedForm() async throws {
        let transport = StubTransport()
        transport.on("POST", path: "/api/v2/token", body: json(["access_token": "tok", "expires_in": 1791066553723457, "token_type": "bearer"]))
        let client = try StorytellerAPIClient(serverURL: server, transport: transport)
        let token = try await client.signIn(usernameOrEmail: "rob", password: "a&b=c d")
        XCTAssertEqual(token.accessToken, "tok")
        let body = String(data: try XCTUnwrap(transport.requests.first?.httpBody), encoding: .utf8)
        XCTAssertEqual(body, "password=a%26b%3Dc%20d&usernameOrEmail=rob")
        XCTAssertNil(transport.requests.first?.value(forHTTPHeaderField: "Authorization"))
    }

    func testCatalogPageFiltersEbookOnlyAndSendsNoMediaFilter() async throws {
        let transport = StubTransport()
        struct Wrapper: Decodable { let entries: [StorytellerBook] }
        let entries = try JSONSerialization.jsonObject(with: fixture("catalog-entries.trimmed.json")) as! [String: Any]
        transport.on(path: "/api/v2/books", body: json(entries["entries"]!))
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: transport)

        let page = try await client.importableBooks(offset: 0, limit: 5, search: "a")
        XCTAssertEqual(page.books.map(\.title).sorted(), ["3.5 - The Churn", "Hatchet", "True Facts That Sound Like Bull$#*t: Nature"])
        XCTAssertEqual(page.nextOffset, 5)
        XCTAssertTrue(page.hasMore)
        let query = try XCTUnwrap(transport.requests.first?.url?.query)
        XCTAssertFalse(query.contains("mediaFilter"))
        XCTAssertTrue(query.contains("search=a"))
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
    }

    func testPickerCoverRequestsSmallAuthenticatedImage() async throws {
        let transport = StubTransport()
        let pixels = Data([1, 2, 3])
        transport.on(path: "/api/v2/books/b1/cover", body: pixels, headers: ["Content-Type": "image/jpeg"])
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: transport)
        let cover = try await client.cover(bookID: "b1")
        XCTAssertEqual(cover, pixels)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.query, "audio=true&w=240&h=240")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
    }

    func testPickerCoverFallsBackToBookCover() async throws {
        let transport = StubTransport()
        let pixels = Data([4, 5, 6])
        transport.on(path: "/api/v2/books/b1/cover", status: 404)
        transport.on(path: "/api/v2/books/b1/cover", body: pixels, headers: ["Content-Type": "image/webp"])
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: transport)
        let cover = try await client.cover(bookID: "b1")
        XCTAssertEqual(cover, pixels)
        XCTAssertEqual(transport.requests.map(\.url?.query), ["audio=true&w=240&h=240", "w=240&h=240"])
    }

    func testPickerCoverMissingIsNil() async throws {
        let transport = StubTransport()
        transport.on(path: "/api/v2/books/b1/cover", status: 404)
        transport.on(path: "/api/v2/books/b1/cover", status: 404)
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: transport)
        let cover = try await client.cover(bookID: "b1")
        XCTAssertNil(cover)
    }

    func testRedirectKeepsAuthorizationOnlyOnSameServer() {
        var previous = URLRequest(url: URL(string: "http://192.168.1.50:8001/api/v2/books/b1/cover")!)
        previous.setValue("Bearer tok", forHTTPHeaderField: "Authorization")
        let sameServer = URLRequest(url: URL(string: "http://192.168.1.50:8001/api/v2/images/abc?s=192")!)
        XCTAssertEqual(StorytellerURLSessionTransport.redirect(sameServer, from: previous)
            .value(forHTTPHeaderField: "Authorization"), "Bearer tok")

        var elsewhere = URLRequest(url: URL(string: "https://cdn.example.com/abc")!)
        elsewhere.setValue("Bearer tok", forHTTPHeaderField: "Authorization")
        XCTAssertNil(StorytellerURLSessionTransport.redirect(elsewhere, from: previous)
            .value(forHTTPHeaderField: "Authorization"))
    }

    func testDownloadRequestUsesExplicitRangeOnly() throws {
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: StubTransport())
        let request = client.downloadRequest(bookID: "b1", format: .audiobookPackage, range: 100...199, ifRange: "\"etag\"")
        XCTAssertEqual(request.url?.query, "format=audiobook-rpf")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=100-199")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Range"), "\"etag\"")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
    }

    func testFileRangeReadsTotalSize() async throws {
        let transport = StubTransport()
        transport.on(path: "/files", status: 206, body: Data([1, 2, 3]), headers: ["Content-Range": "bytes 0-2/107693123"])
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: transport)
        let result = try await client.fileRange(bookID: "b1", format: .readaloud, range: 0...2)
        XCTAssertEqual(result.totalSize, 107_693_123)
        XCTAssertEqual(result.data.count, 3)
    }

    func testSameOriginRules() {
        XCTAssertTrue(StorytellerAPIClient.sameOrigin(URL(string: "http://h:8001/a"), URL(string: "http://H:8001/b")))
        XCTAssertFalse(StorytellerAPIClient.sameOrigin(URL(string: "http://h:8001/a"), URL(string: "http://cdn.example/b")))
        XCTAssertFalse(StorytellerAPIClient.sameOrigin(URL(string: "https://h/a"), URL(string: "http://h/a")))
        XCTAssertTrue(StorytellerAPIClient.sameOrigin(URL(string: "https://h/a"), URL(string: "https://h:443/a")))
    }

    // MARK: - Server quirks

    func testMissingPositionIsNil() async throws {
        let transport = StubTransport()
        transport.on(path: "/positions", status: 404, body: json(["message": "No position found"]))
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: transport)
        let position = try await client.position(bookID: "b1")
        XCTAssertNil(position)
    }

    func testPositionConflictIsSuperseded() async throws {
        let transport = StubTransport()
        transport.on("POST", path: "/positions", status: 409, body: json(["message": "Position already exists with a later timestamp"]))
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: transport)
        let position = StorytellerPosition(locator: .init(href: "a.mp3", type: "audio/mpeg", title: nil, locations: nil), timestamp: 1)
        let result = try await client.updatePosition(bookID: "b1", position: position)
        XCTAssertEqual(result, .superseded)
        let sent = try JSONDecoder().decode(StorytellerPosition.self, from: try XCTUnwrap(transport.requests.first?.httpBody))
        XCTAssertEqual(sent.timestamp, 1)
    }

    func testPositionWriteToDeletedBookIsServerError() async throws {
        let transport = StubTransport()
        transport.on("POST", path: "/positions", status: 500)
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: transport)
        let position = StorytellerPosition(locator: .init(href: "a.mp3", type: "audio/mpeg", title: nil, locations: nil), timestamp: 1)
        do {
            _ = try await client.updatePosition(bookID: "gone", position: position)
            XCTFail("expected error")
        } catch let error as StorytellerAPIError {
            XCTAssertEqual(error, .server(status: 500))
        }
    }

    func testForbiddenStatusChange() async throws {
        let transport = StubTransport()
        transport.on("PUT", path: "/status", status: 403)
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: transport)
        do {
            try await client.setStatus(bookID: "b1", statusUUID: "s")
            XCTFail("expected error")
        } catch let error as StorytellerAPIError {
            XCTAssertEqual(error, .forbidden)
        }
    }

    func testRateLimitCarriesRetryAfter() async throws {
        let transport = StubTransport()
        transport.on(path: "/statuses", status: 429, headers: ["Retry-After": "120"])
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: transport)
        do {
            _ = try await client.statuses()
            XCTFail("expected error")
        } catch let error as StorytellerAPIError {
            XCTAssertEqual(error, .rateLimited(retryAfter: 120))
            XCTAssertTrue(error.isTransient)
        }
    }

    func testTransportFailureIsTransient() async throws {
        let client = try StorytellerAPIClient(serverURL: server, token: "tok", transport: StubTransport())
        do {
            _ = try await client.statuses()
            XCTFail("expected error")
        } catch let error as StorytellerAPIError {
            XCTAssertEqual(error, .transport(.cannotFindHost))
            XCTAssertTrue(error.isTransient)
        }
    }

    func testExpiredSessionRenewsOnceAndRetries() async throws {
        let transport = StubTransport()
        transport.on(path: "/statuses", status: 401)
        transport.on(path: "/statuses", body: try fixture("statuses.json"))
        let renewals = Counter()
        let client = try StorytellerAPIClient(serverURL: server, token: "old", transport: transport, reauthenticate: {
            await renewals.increment(); return "new"
        })
        let statuses = try await client.statuses()
        XCTAssertFalse(statuses.isEmpty)
        let renewalCount = await renewals.value
        XCTAssertEqual(renewalCount, 1)
        XCTAssertEqual(transport.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer new")
        XCTAssertEqual(client.currentToken, "new")
    }

    func testSecondUnauthorizedAfterRenewalFails() async throws {
        let transport = StubTransport()
        transport.on(path: "/statuses", status: 401)
        transport.on(path: "/statuses", status: 401)
        let client = try StorytellerAPIClient(serverURL: server, token: "old", transport: transport, reauthenticate: { "new" })
        do {
            _ = try await client.statuses()
            XCTFail("expected error")
        } catch let error as StorytellerAPIError {
            XCTAssertEqual(error, .unauthorized)
        }
    }

    actor Counter {
        var value = 0
        func increment() { value += 1 }
    }

    // MARK: - Account store and connection

    private func makeStore() -> (StorytellerAccountStore, MemorySecrets, UserDefaults) {
        let suite = "StorytellerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let secrets = MemorySecrets()
        return (StorytellerAccountStore(defaults: defaults, secrets: secrets), secrets, defaults)
    }

    private func stubConnect(_ transport: StubTransport, userID: String, permissions: [String: Bool]? = nil) {
        transport.on("POST", path: "/api/v2/token", body: json(["access_token": "tok-\(userID)", "token_type": "bearer"]))
        transport.on(path: "/api/v2/user", body: json([
            "id": userID, "username": "rob",
            "permissions": permissions ?? ["bookList": true, "bookRead": true, "bookDownload": true]
        ]))
        transport.on(path: "/api/v2/server/details", body: json(["version": "3.0.0-beta.40"]))
    }

    func testConnectStoresAccountAndSecrets() async throws {
        let (store, secrets, _) = makeStore()
        let transport = StubTransport()
        stubConnect(transport, userID: "user-a")
        let service = StorytellerConnectionService(store: store, transport: transport)

        let account = try await service.connect(serverURL: server, username: "rob", password: "pw")

        XCTAssertEqual(account.userID, "user-a")
        XCTAssertEqual(account.serverVersion, "3.0.0-beta.40")
        XCTAssertEqual(store.account, account)
        XCTAssertEqual(secrets.values["password"], "pw")
        XCTAssertEqual(secrets.values["session-token"], "tok-user-a")
        XCTAssertEqual(store.accountGeneration, 1)
    }

    func testReconnectingSameUserKeepsConnectionAndGeneration() async throws {
        let (store, _, _) = makeStore()
        let transport = StubTransport()
        stubConnect(transport, userID: "user-a")
        stubConnect(transport, userID: "user-a")
        let service = StorytellerConnectionService(store: store, transport: transport)
        let first = try await service.connect(serverURL: server, username: "rob", password: "pw")
        let second = try await service.connect(serverURL: server, username: "rob", password: "pw")
        XCTAssertEqual(first.connectionID, second.connectionID)
        XCTAssertEqual(store.accountGeneration, 1)
    }

    func testConnectingDifferentUserStartsNewGeneration() async throws {
        let (store, _, _) = makeStore()
        let transport = StubTransport()
        stubConnect(transport, userID: "user-a")
        stubConnect(transport, userID: "user-b")
        let service = StorytellerConnectionService(store: store, transport: transport)
        let first = try await service.connect(serverURL: server, username: "rob", password: "pw")
        let second = try await service.connect(serverURL: server, username: "other", password: "pw")
        XCTAssertNotEqual(first.connectionID, second.connectionID)
        XCTAssertEqual(store.accountGeneration, 2)
    }

    func testConnectRejectsMissingPermissions() async throws {
        let (store, secrets, _) = makeStore()
        let transport = StubTransport()
        stubConnect(transport, userID: "user-a", permissions: ["bookList": true, "bookRead": true])
        let service = StorytellerConnectionService(store: store, transport: transport)
        do {
            _ = try await service.connect(serverURL: server, username: "rob", password: "pw")
            XCTFail("expected error")
        } catch let error as StorytellerAccountError {
            XCTAssertEqual(error, .missingPermissions(["bookDownload"]))
        }
        XCTAssertNil(store.account)
        XCTAssertTrue(secrets.values.isEmpty)
    }

    func testSilentRenewalRefusesDifferentUser() async throws {
        let (store, _, _) = makeStore()
        let transport = StubTransport()
        stubConnect(transport, userID: "user-a")
        let service = StorytellerConnectionService(store: store, transport: transport)
        let account = try await service.connect(serverURL: server, username: "rob", password: "pw")

        stubConnect(transport, userID: "user-b")
        do {
            _ = try await StorytellerConnectionService.renew(account: account, store: store, transport: transport, now: Date.init)
            XCTFail("expected error")
        } catch let error as StorytellerAccountError {
            XCTAssertEqual(error, .accountChanged)
        }
    }

    func testClientFromServiceRenewsWithStoredPassword() async throws {
        let (store, secrets, _) = makeStore()
        let transport = StubTransport()
        stubConnect(transport, userID: "user-a")
        let service = StorytellerConnectionService(store: store, transport: transport)
        try await service.connect(serverURL: server, username: "rob", password: "pw")

        transport.on(path: "/statuses", status: 401)
        stubConnect(transport, userID: "user-a")
        transport.on(path: "/statuses", body: try fixture("statuses.json"))
        let client = try service.makeClient()
        _ = try await client.statuses()

        let renewalBody = transport.requests.filter { $0.url?.path.hasSuffix("/token") == true }.last?.httpBody
        XCTAssertEqual(String(data: try XCTUnwrap(renewalBody), encoding: .utf8), "password=pw&usernameOrEmail=rob")
        XCTAssertEqual(secrets.values["session-token"], "tok-user-a")
    }

    func testSignOutBumpsGenerationAndClearsSecrets() async throws {
        let (store, secrets, _) = makeStore()
        let transport = StubTransport()
        stubConnect(transport, userID: "user-a")
        try await StorytellerConnectionService(store: store, transport: transport)
            .connect(serverURL: server, username: "rob", password: "pw")

        let generation = try store.signOut()

        XCTAssertEqual(generation, 2)
        XCTAssertNil(store.account)
        XCTAssertTrue(secrets.values.isEmpty)
    }
}
