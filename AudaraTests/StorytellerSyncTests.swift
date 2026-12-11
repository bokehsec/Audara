import XCTest
import CoreData
@testable import Audara

/// ST-05: progress, completion, restart and status delivery; conflicts; check-on-open.
@MainActor
final class StorytellerSyncTests: XCTestCase {

    typealias Stub = StorytellerAPIClientTests.StubTransport

    private var persistence: PersistenceController!
    private var context: NSManagedObjectContext!
    private var store: StorytellerAccountStore!
    private var transport: Stub!
    private var bridge: StorytellerProgressBridge!
    private var book: Audiobook!
    private var playing = false
    private var live: Double?

    private let bookID = "b1"

    override func setUp() async throws {
        persistence = PersistenceController(inMemory: true)
        context = persistence.viewContext
        store = StorytellerAccountStore(defaults: UserDefaults(suiteName: "STSync-\(UUID().uuidString)")!,
                                        secrets: StorytellerAPIClientTests.MemorySecrets())
        try store.save(StorytellerAccount(connectionID: "conn", serverURL: "http://h:8001", userID: "u", username: "rob",
                                          serverVersion: nil, addedAt: Date(), lastSignedInAt: nil), password: "pw", token: "tok")
        store.bumpGeneration()
        transport = Stub()
        bridge = StorytellerProgressBridge(context: context, accounts: store,
                                           connection: StorytellerConnectionService(store: store, transport: transport))
        bridge.isPlaying = { [unowned self] _ in self.playing }
        bridge.livePosition = { [unowned self] _ in self.live }

        book = Audiobook(context: context)
        book.id = UUID(); book.title = "Book"; book.dateAdded = Date()
        book.fileURL = URL(fileURLWithPath: "/tmp/a.mp3"); book.duration = 100
        let link = try ExternalLinkRepository(context: context).findOrCreateLink(
            for: .init(provider: .storyteller, connectionID: "conn", remoteAccountID: "u", remoteBookID: bookID), audiobook: book)
        let map = StorytellerTrackMap(fingerprint: "d:1", tracks: [.init(href: "a.mp3", type: "audio/mpeg", serverDuration: 100, localStart: 0)])
        link.trackMapData = try JSONEncoder().encode(map)
        link.lastAcknowledgedRemoteTimestampMs = 1_000_000
        try context.save()
    }

    override func tearDown() async throws {
        bridge = nil; book = nil; context = nil; persistence = nil
    }

    private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }
    private func mutations() throws -> [ExternalSyncMutation] {
        let request = ExternalSyncMutation.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "sequence", ascending: true)]
        return try context.fetch(request)
    }
    private func stubStatuses() {
        transport.on(path: "/api/v2/statuses", body: json([["uuid": "reading", "name": "Reading"], ["uuid": "read", "name": "Read"]]))
    }
    private func stubBook(status: String) {
        transport.on(path: "/api/v2/books/\(bookID)", body: json(["uuid": bookID, "title": "Book", "status": ["uuid": "s", "name": status]]))
    }
    private func sentPosition() throws -> StorytellerPosition? {
        guard let body = transport.requests.first(where: { $0.httpMethod == "POST" && $0.url?.path.hasSuffix("/positions") == true })?.httpBody else { return nil }
        return try JSONDecoder().decode(StorytellerPosition.self, from: body)
    }

    // MARK: - Intake

    func testProgressEventQueuesWithOriginalTimeAndDelivers() async throws {
        book.currentTime = 42
        // A Watch event that happened earlier than it arrives.
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(try mutations().map(\.occurredAtMs), [2_000_000])

        transport.on("POST", path: "/positions", status: 204)
        await bridge.deliverer.deliverPending()

        let sent = try XCTUnwrap(sentPosition())
        XCTAssertEqual(sent.timestamp, 2_000_000)
        XCTAssertEqual(sent.locator.href, "a.mp3")
        XCTAssertEqual(sent.locator.timeFragmentSeconds, 42)
        XCTAssertTrue(try mutations().isEmpty)
        XCTAssertEqual(book.externalLink?.lastAcknowledgedRemoteTimestampMs, 2_000_000)
    }

    func testImportEchoIsSuppressed() throws {
        book.currentTime = 10
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 1_000))
        XCTAssertTrue(try mutations().isEmpty)
    }

    func testUnlinkedBookProducesNothing() throws {
        let other = Audiobook(context: context)
        other.id = UUID(); other.title = "Local"; other.dateAdded = Date(); other.fileURL = URL(fileURLWithPath: "/tmp/b.mp3")
        try context.save()
        bridge.handleProgressEvent(audiobookID: other.id!, at: Date(timeIntervalSince1970: 5_000))
        XCTAssertTrue(try mutations().isEmpty)
    }

    func testPlayingSavesAreThrottledButPauseIsNot() throws {
        playing = true
        live = 10
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 2_000))
        live = 15
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 2_005))
        XCTAssertEqual(try mutations().map(\.positionSeconds), [10])

        playing = false
        live = 16
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 2_006))
        XCTAssertEqual(try mutations().map(\.positionSeconds), [16])
    }

    func testRelistenToFinishedBookSendsProgressNotCompletion() throws {
        book.isCompleted = true
        book.currentTime = 40
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(try mutations().map(\.intent), ["progress"])
    }

    // MARK: - Completion and restart

    func testCompletionSendsEndOfBookThenExplicitReadForCustomStatus() async throws {
        book.isCompleted = true
        book.currentTime = 0   // local completion resets to zero
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 3_000))
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 3_001))
        XCTAssertEqual(try mutations().map(\.intent), ["completion"])

        transport.on("POST", path: "/positions", status: 204)
        stubStatuses()
        stubBook(status: "Downloads")
        transport.on("PUT", path: "/status", status: 204)
        await bridge.deliverer.deliverPending()

        let sent = try XCTUnwrap(sentPosition())
        XCTAssertEqual(sent.locator.locations?.totalProgression, 1.0)
        let put = try XCTUnwrap(transport.requests.first { $0.httpMethod == "PUT" })
        XCTAssertEqual(try JSONSerialization.jsonObject(with: put.httpBody!) as? [String: String], ["status": "read"])
        XCTAssertTrue(try mutations().isEmpty)
    }

    func testCompletionSkipsReadWhenServerAlreadyPromoted() async throws {
        bridge.recordCompletion(book, at: Date(timeIntervalSince1970: 3_000))
        transport.on("POST", path: "/positions", status: 204)
        stubStatuses()
        stubBook(status: "Read")
        await bridge.deliverer.deliverPending()
        XCTAssertNil(transport.requests.first { $0.httpMethod == "PUT" })
    }

    func testStartAgainSetsReadingThenPosition() async throws {
        book.currentTime = 100
        bridge.recordRestart(book, at: Date(timeIntervalSince1970: 4_000))
        stubStatuses()
        stubBook(status: "Read")
        transport.on("PUT", path: "/status", status: 204)
        transport.on("POST", path: "/positions", status: 204)
        await bridge.deliverer.deliverPending()

        let methods = transport.requests.map { "\($0.httpMethod ?? "GET") \($0.url!.lastPathComponent)" }
        let putIndex = try XCTUnwrap(methods.firstIndex(of: "PUT status"))
        let postIndex = try XCTUnwrap(methods.firstIndex(of: "POST positions"))
        XCTAssertLessThan(putIndex, postIndex)
        XCTAssertEqual(try sentPosition()?.locator.timeFragmentSeconds, 0)
    }

    // MARK: - Failures

    func testConflictDropsWriteAndLaterWorkStillSends() async throws {
        book.currentTime = 20
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 2_000))
        transport.on("POST", path: "/positions", status: 409, body: json(["message": "later"]))
        transport.on(path: "/positions", body: json(["locator": ["href": "a.mp3", "type": "audio/mpeg", "locations": ["fragments": ["t=80"]]],
                                                     "timestamp": 9_000_000]))
        await bridge.deliverer.deliverPending()
        XCTAssertTrue(try mutations().isEmpty)
        XCTAssertEqual(book.externalLink?.remoteOfferPositionSeconds?.doubleValue, 80)

        book.currentTime = 25
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 9_500))
        transport.on("POST", path: "/positions", status: 204)
        await bridge.deliverer.deliverPending()
        XCTAssertTrue(try mutations().isEmpty)
    }

    func testOutageRetriesLaterAndHoldsThatBooksLaterChanges() async throws {
        bridge.recordCompletion(book, at: Date(timeIntervalSince1970: 3_000))
        book.isCompleted = false
        book.currentTime = 5
        bridge.recordRestart(book, at: Date(timeIntervalSince1970: 3_100))
        // No stubs: every request fails with a transport error.
        let now = Date()
        await bridge.deliverer.deliverPending(now: now)

        let all = try mutations()
        XCTAssertEqual(all.map(\.intent), ["completion", "restart"])
        XCTAssertNotNil(all[0].nextAttemptAt)
        XCTAssertEqual(all[1].attempts, 0, "a later change for the same book must wait")
        XCTAssertEqual(transport.requests.filter { $0.url?.path.hasSuffix("/positions") == true }.count, 1)
        XCTAssertNotNil(bridge.deliverer.nextRetryAt)
    }

    func testRejectedSignInBlocksWork() async throws {
        book.currentTime = 20
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 2_000))
        transport.on("POST", path: "/positions", status: 401)
        transport.on("POST", path: "/api/v2/token", status: 401)
        await bridge.deliverer.deliverPending()
        XCTAssertEqual(try mutations().first?.blockedReason, "authenticationRequired")
        XCTAssertEqual(bridge.deliverer.summary().blockedReasons["authenticationRequired"], 1)
        XCTAssertEqual(StorytellerSettingsViewModel.describe(bridge.deliverer.summary()), "Sign in again to sync")
    }

    func testDeletedServerBookBlocksInsteadOfRetrying() async throws {
        book.currentTime = 20
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 2_000))
        transport.on("POST", path: "/positions", status: 500)
        transport.on(path: "/api/v2/books/\(bookID)", status: 404, body: json(["message": "Book not found"]))
        await bridge.deliverer.deliverPending()
        XCTAssertEqual(try mutations().first?.blockedReason, "bookRemoved")
    }

    func testCorruptTrackMapBlocksAsMappingProblem() async throws {
        book.externalLink?.trackMapData = Data("{".utf8)
        book.currentTime = 20
        bridge.handleProgressEvent(audiobookID: book.id!, at: Date(timeIntervalSince1970: 2_000))
        await bridge.deliverer.deliverPending()
        XCTAssertEqual(try mutations().first?.blockedReason, "mappingInvalid")
        XCTAssertTrue(transport.requests.isEmpty)
    }

    // MARK: - Check on open

    func testNewerDistantServerPositionIsOffered() async throws {
        book.currentTime = 10
        book.lastPlayedDate = Date(timeIntervalSince1970: 1_500)
        transport.on(path: "/positions", body: json(["locator": ["href": "a.mp3", "type": "audio/mpeg", "locations": ["fragments": ["t=70"]]],
                                                     "timestamp": 2_000_000]))
        await bridge.checkRemotePosition(for: book)

        let offer = try XCTUnwrap(bridge.offer)
        XCTAssertEqual(offer.localSeconds, 70)
        XCTAssertFalse(offer.isApproximate)
        XCTAssertEqual(book.currentTime, 10, "never applied automatically")

        bridge.acceptOffer()
        XCTAssertNil(bridge.offer)
        XCTAssertEqual(book.currentTime, 70)
        XCTAssertEqual(book.externalLink?.remoteOfferTimestampMs, 2_000_000)

        // The same server position is not offered again.
        transport.on(path: "/positions", body: json(["locator": ["href": "a.mp3", "type": "audio/mpeg", "locations": ["fragments": ["t=70"]]],
                                                     "timestamp": 2_000_000]))
        book.currentTime = 10
        await bridge.checkRemotePosition(for: book)
        XCTAssertNil(bridge.offer)
    }

    func testOlderOrNearbyServerPositionIsNotOffered() async throws {
        book.currentTime = 60
        book.lastPlayedDate = Date(timeIntervalSince1970: 3_000)
        transport.on(path: "/positions", body: json(["locator": ["href": "a.mp3", "type": "audio/mpeg", "locations": ["fragments": ["t=5"]]],
                                                     "timestamp": 2_000_000]))
        await bridge.checkRemotePosition(for: book)
        XCTAssertNil(bridge.offer, "older than local listening")

        transport.on(path: "/positions", body: json(["locator": ["href": "a.mp3", "type": "audio/mpeg", "locations": ["fragments": ["t=65"]]],
                                                     "timestamp": 4_000_000]))
        await bridge.checkRemotePosition(for: book)
        XCTAssertNil(bridge.offer, "newer but within a few seconds")
    }

    func testDismissedOfferIsRemembered() async throws {
        book.currentTime = 10
        transport.on(path: "/positions", body: json(["locator": ["href": "a.mp3", "type": "audio/mpeg", "locations": ["fragments": ["t=90"]]],
                                                     "timestamp": 5_000_000]))
        await bridge.checkRemotePosition(for: book)
        XCTAssertNotNil(bridge.offer)
        bridge.dismissOffer()
        XCTAssertEqual(book.currentTime, 10)
        XCTAssertEqual(book.externalLink?.remoteOfferTimestampMs, 5_000_000)
    }
}
