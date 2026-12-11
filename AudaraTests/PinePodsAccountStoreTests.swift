import XCTest
@testable import Audara

final class PinePodsAccountStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var secrets: StorytellerAPIClientTests.MemorySecrets!
    private var store: PinePodsAccountStore!
    private var transport: PinePodsStubTransport!
    private var service: PinePodsConnectionService!

    override func setUp() {
        defaults = UserDefaults(suiteName: "PPAccount-\(UUID().uuidString)")!
        secrets = StorytellerAPIClientTests.MemorySecrets()
        store = PinePodsAccountStore(defaults: defaults, secrets: secrets)
        transport = PinePodsStubTransport()
        service = PinePodsConnectionService(store: store, transport: transport)
    }

    private func stubHealthy(userID: Int = 2) {
        transport.on("GET", "/api/pinepods_check", json: ["status_code": 200, "pinepods_instance": true])
        transport.on("GET", "/api/data/get_user", json: ["status": "success", "retrieved_id": userID])
    }

    // MARK: Address handling

    func testCandidateURLs() {
        XCTAssertEqual(PinePodsConnectionService.candidateURLs(from: "http://pinepods.local:8040/").map(\.absoluteString),
                       ["http://pinepods.local:8040"])
        XCTAssertEqual(PinePodsConnectionService.candidateURLs(from: "pinepods.local:8040").map(\.absoluteString),
                       ["http://pinepods.local:8040", "https://pinepods.local:8040"])
        XCTAssertEqual(PinePodsConnectionService.candidateURLs(from: "192.168.1.51").map(\.absoluteString),
                       ["http://192.168.1.51", "https://192.168.1.51"])
        XCTAssertEqual(PinePodsConnectionService.candidateURLs(from: "pods.example.com").map(\.absoluteString),
                       ["https://pods.example.com", "http://pods.example.com"])
        XCTAssertEqual(PinePodsConnectionService.candidateURLs(from: "https://x.example.com//").map(\.absoluteString),
                       ["https://x.example.com"])
        XCTAssertTrue(PinePodsConnectionService.candidateURLs(from: "   ").isEmpty)
        XCTAssertTrue(PinePodsConnectionService.candidateURLs(from: "ftp://x").isEmpty)
    }

    // MARK: Connect

    func testConnectStoresAccountAndKey() async throws {
        stubHealthy(userID: 7)
        let account = try await service.connect(serverURL: "pinepods.local:8040/", apiKey: "  KEY123 \n")
        XCTAssertEqual(account.serverURL, "http://pinepods.local:8040")
        XCTAssertEqual(account.userID, 7)
        XCTAssertEqual(store.account, account)
        XCTAssertEqual(try store.apiKey(), "KEY123")
        XCTAssertFalse(store.needsAttention)
        // The key is never written to UserDefaults.
        XCTAssertFalse(defaults.dictionaryRepresentation().values.contains { String(describing: $0).contains("KEY123") })
        // pinepods_check goes out without the key.
        XCTAssertNil(transport.requests(path: "/api/pinepods_check")[0].value(forHTTPHeaderField: "Api-Key"))
    }

    func testEachConnectGetsANewConnectionID() async throws {
        stubHealthy()
        let first = try await service.connect(serverURL: "http://h:8040", apiKey: "k")
        let second = try await service.connect(serverURL: "http://h:8040", apiKey: "k")
        XCTAssertNotEqual(first.connectionID, second.connectionID)
    }

    func testFallsBackToHTTPSWhenHTTPIsUnreachable() async throws {
        transport.on("GET", "/api/pinepods_check", json: ["pinepods_instance": true])
        transport.on("GET", "/api/data/get_user", json: ["retrieved_id": 2])
        // The stub cannot tell schemes apart, so prove the order instead: both candidates are tried
        // in sequence when the first one fails at the transport.
        transport.failAll(with: URLError(.cannotConnectToHost))
        do { _ = try await service.connect(serverURL: "pods.local", apiKey: "k"); XCTFail() } catch {
            XCTAssertEqual(error as? PinePodsAccountError, .serverUnreachable)
        }
        XCTAssertEqual(transport.requests.map { $0.url?.scheme }, ["http", "https"])
        XCTAssertNil(store.account)
    }

    func testNotAPinePodsServer() async throws {
        transport.on("GET", "/api/pinepods_check", json: ["hello": "world"])
        do { _ = try await service.connect(serverURL: "http://h", apiKey: "k"); XCTFail() } catch {
            XCTAssertEqual(error as? PinePodsAccountError, .notPinePods)
        }
        XCTAssertNil(store.account)
        XCTAssertNil(try store.apiKey())
    }

    func testRejectedKey() async throws {
        transport.on("GET", "/api/pinepods_check", json: ["pinepods_instance": true])
        transport.on("GET", "/api/data/get_user", status: 401, json: ["error": "bad key"])
        do { _ = try await service.connect(serverURL: "http://h:8040", apiKey: "nope"); XCTFail() } catch {
            XCTAssertEqual(error as? PinePodsAccountError, .keyRejected)
        }
        XCTAssertNil(store.account)
        XCTAssertNil(try store.apiKey())
    }

    func testBadInput() async {
        do { _ = try await service.connect(serverURL: "", apiKey: "k"); XCTFail() } catch {
            XCTAssertEqual(error as? PinePodsAccountError, .invalidAddress)
        }
        do { _ = try await service.connect(serverURL: "http://h", apiKey: "  "); XCTFail() } catch {
            XCTAssertEqual(error as? PinePodsAccountError, .keyRejected)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    @MainActor
    func testMessagesArePlainLanguage() {
        for error in [PinePodsAccountError.invalidAddress, .serverUnreachable, .notPinePods, .keyRejected, .keychain(-1)] {
            let text = PinePodsSettingsViewModel.message(for: error)
            XCTAssertFalse(text.isEmpty)
            XCTAssertFalse(text.contains("PinePodsAccountError"))
        }
        XCTAssertTrue(PinePodsSettingsViewModel.message(for: PinePodsAccountError.keyRejected).contains("API Keys"))
    }

    // MARK: Sign out and attention state

    func testSignOutRemovesKeyAndAccount() async throws {
        stubHealthy()
        _ = try await service.connect(serverURL: "http://h:8040", apiKey: "k")
        store.needsAttention = true
        store.lastSyncAt = Date()
        store.remoteShowCount = 36
        try store.signOut()
        XCTAssertNil(store.account)
        XCTAssertNil(try store.apiKey())
        XCTAssertFalse(store.needsAttention)
        XCTAssertNil(store.lastSyncAt)
        XCTAssertEqual(store.remoteShowCount, 0)
        XCTAssertThrowsError(try service.makeClient())
    }

    func testMakeClientUsesStoredKeyAndUser() async throws {
        stubHealthy(userID: 4)
        _ = try await service.connect(serverURL: "http://h:8040", apiKey: "KEYX")
        let client = try service.makeClient()
        XCTAssertEqual(client.userID, 4)
        XCTAssertTrue(client.streamURL(episodeID: 1)?.absoluteString.contains("KEYX") == true)
    }
}
