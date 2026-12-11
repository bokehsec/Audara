import XCTest
import CoreData
@testable import Audara

@MainActor
final class PinePodsAdSkipCoordinatorTests: XCTestCase {
    private var persistence: PersistenceController!
    private var context: NSManagedObjectContext!
    private var store: PinePodsAccountStore!
    private var transport: PinePodsStubTransport!
    private var coordinator: PinePodsAdSkipCoordinator!
    private var podcast: Podcast!
    private var episode: Episode!
    private var showLink: PinePodsPodcastLink!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var online = true
    private var resumed: [UUID] = []
    private var rangesChanged = 0

    private let conn = "conn-1"
    private let secret = "SECRET-KEY-123"

    override func setUp() async throws {
        persistence = PersistenceController(inMemory: true)
        context = persistence.viewContext
        store = PinePodsAccountStore(defaults: UserDefaults(suiteName: "PPAd-\(UUID().uuidString)")!,
                                     secrets: StorytellerAPIClientTests.MemorySecrets())
        try store.save(PinePodsAccount(connectionID: conn, serverURL: "http://pp:8040", userID: 2, addedAt: Date(), serverVersion: nil), apiKey: secret)
        store.adRemovalReady = true
        transport = PinePodsStubTransport()
        // These tests are about the per-show switch (master on, no playlists chosen); playlists
        // have their own tests.
        let defaults = UserDefaults(suiteName: "PPAdD-\(UUID().uuidString)")!
        defaults.set(true, forKey: PinePodsAdSkipCoordinator.masterSwitchKey)
        defaults.set(true, forKey: PinePodsAdSkipCoordinator.migrationKey)
        coordinator = PinePodsAdSkipCoordinator(context: context, accounts: store,
                                                connection: PinePodsConnectionService(store: store, transport: transport),
                                                defaults: defaults)
        coordinator.now = { [unowned self] in self.clock }
        coordinator.isNetworkAvailable = { [unowned self] in self.online }
        coordinator.isAppActive = { true }
        coordinator.resumeDownload = { [unowned self] in self.resumed.append($0) }
        coordinator.playbackRangesChanged = { [unowned self] in self.rangesChanged += 1 }

        podcast = PinePodsTestLibrary.makePodcast(context)
        episode = PinePodsTestLibrary.makeEpisode(context, in: podcast)
        showLink = PinePodsPodcastLink(context: context)
        showLink.connectionID = conn
        showLink.remotePodcastID = 7
        showLink.skipAdsEnabled = true
        showLink.podcast = podcast
        try context.save()
    }

    override func tearDown() async throws {
        coordinator.deactivate()
        AudioManager.shared.adSkipRangesProvider = nil
        coordinator = nil; episode = nil; podcast = nil; showLink = nil; context = nil; persistence = nil
    }

    // MARK: Helpers

    private func makeDownload(manual: Bool, retryCount: Int32 = 0) throws -> Download {
        let download = Download(context: context)
        download.id = UUID()
        download.status = "queued"
        download.downloadSource = manual ? "manual" : "auto-new"
        download.retryCount = retryCount
        download.episode = episode
        try context.save()
        return download
    }

    private func stubEpisodeKnown(downloaded: Bool) {
        transport.on("GET", "/get_episode_id_ep_name", body: Data("100".utf8))
        transport.on("POST", "/get_episode_metadata", json: ["episode": ["episodeid": 100, "is_downloaded": downloaded]])
    }

    private func detectRequests() -> [URLRequest] { transport.requests(path: "/detect_ads") }

    private func settle(_ id: UUID) async { await coordinator.awaitPreparation(of: id) }

    private func makeLink(remoteID: Int64 = 100) throws -> PinePodsEpisodeLink {
        let link = PinePodsEpisodeLink(context: context)
        link.connectionID = conn
        link.remoteEpisodeID = remoteID
        link.episode = episode
        try context.save()
        return link
    }

    // MARK: Download source: server has the file

    func testServerHasFileUsesServerCopy() async throws {
        stubEpisodeKnown(downloaded: true)
        let download = try makeDownload(manual: false)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
        await settle(episode.id!)
        XCTAssertEqual(resumed, [episode.id!])

        guard case .server(let url) = coordinator.downloadSource(for: episode, download: download) else {
            return XCTFail("expected the server's copy")
        }
        XCTAssertEqual(url.scheme, "http")   // never upgraded: the server is plain http on the LAN
        XCTAssertTrue(url.path.hasSuffix("/api/data/stream/100"))
        XCTAssertTrue(PinePodsAdSkipCoordinator.isServerStreamURL(url))
        XCTAssertTrue(detectRequests().isEmpty)
        XCTAssertEqual(episode.pinepodsLink?.remoteEpisodeID, 100)
    }

    // MARK: Download source: not on the server yet

    func testNotYetManualUsesPublisherAndAsksServerToFetch() async throws {
        stubEpisodeKnown(downloaded: false)
        transport.on("POST", "/detect_ads", json: [:])
        let download = try makeDownload(manual: true)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
        await settle(episode.id!)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
        XCTAssertNotNil(episode.pinepodsLink?.adDetectionRequestedAt)

        for _ in 0..<40 where detectRequests().isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        let requests = detectRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(transport.body(of: requests[0])["download_first"] as? Bool, true)
    }

    func testNotYetAutomaticWaitsThenGetsServerCopy() async throws {
        stubEpisodeKnown(downloaded: false)
        transport.on("POST", "/detect_ads", json: [:])
        let download = try makeDownload(manual: false)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
        await settle(episode.id!)
        XCTAssertTrue(resumed.isEmpty, "still waiting: the download stays deferred")
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
        XCTAssertEqual(detectRequests().count, 1)
        XCTAssertEqual(transport.body(of: detectRequests()[0])["download_first"] as? Bool, true)

        // 60 s later: too soon to ask again.
        clock.addTimeInterval(60)
        await coordinator.recheckWaiting()
        XCTAssertEqual(transport.requests(path: "/get_episode_metadata").count, 1)

        // 100 s: asks again, still not there; detection is not requested a second time.
        clock.addTimeInterval(40)
        await coordinator.recheckWaiting()
        XCTAssertEqual(transport.requests(path: "/get_episode_metadata").count, 2)
        XCTAssertTrue(resumed.isEmpty)
        XCTAssertEqual(detectRequests().count, 1)

        // The server has it now.
        stubEpisodeKnown(downloaded: true)
        clock.addTimeInterval(100)
        await coordinator.recheckWaiting()
        XCTAssertEqual(resumed, [episode.id!])
        guard case .server = coordinator.downloadSource(for: episode, download: download) else {
            return XCTFail("expected the server's copy")
        }
    }

    func testAutomaticWaitGivesUpAfterTwentyMinutes() async throws {
        stubEpisodeKnown(downloaded: false)
        transport.on("POST", "/detect_ads", json: [:])
        let download = try makeDownload(manual: false)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
        await settle(episode.id!)

        clock.addTimeInterval(19 * 60)
        await coordinator.recheckWaiting()
        XCTAssertTrue(resumed.isEmpty)

        clock.addTimeInterval(2 * 60)
        await coordinator.recheckWaiting()
        XCTAssertEqual(resumed, [episode.id!])
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
    }

    func testWaitingSurvivesRelaunchWithoutAskingAgain() async throws {
        stubEpisodeKnown(downloaded: false)
        transport.on("POST", "/detect_ads", json: [:])
        let download = try makeDownload(manual: false)
        _ = coordinator.downloadSource(for: episode, download: download)
        await settle(episode.id!)

        // A new coordinator (relaunch) re-evaluates the still-queued download from stored state.
        let reborn = PinePodsAdSkipCoordinator(context: context, accounts: store,
                                               connection: PinePodsConnectionService(store: store, transport: transport),
                                               defaults: coordinator.defaults)
        reborn.now = { [unowned self] in self.clock.addingTimeInterval(300) }
        reborn.isNetworkAvailable = { true }
        reborn.resumeDownload = { _ in }
        XCTAssertEqual(reborn.downloadSource(for: episode, download: download), .waiting)
        await reborn.awaitPreparation(of: episode.id!)
        XCTAssertEqual(detectRequests().count, 1, "the 5-minute-old request is still live")
    }

    // MARK: Download source: failures and switches

    func testOfflineUsesPublisherImmediately() throws {
        online = false
        let download = try makeDownload(manual: false)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testUnauthorizedUsesPublisher() async throws {
        transport.on("GET", "/get_episode_id_ep_name", status: 401, body: Data())
        let download = try makeDownload(manual: false)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
        await settle(episode.id!)
        XCTAssertEqual(resumed, [episode.id!])
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
    }

    func testUnreachableServerFallsBackAndIsSkippedForAMinute() async throws {
        transport.failAll(with: URLError(.cannotConnectToHost))
        let download = try makeDownload(manual: false)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
        await settle(episode.id!)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)

        let requestsSoFar = transport.requests.count
        let other = PinePodsTestLibrary.makeEpisode(context, in: podcast, title: "Two", url: "https://cdn.example.com/2.mp3")
        let otherDownload = Download(context: context)
        otherDownload.id = UUID(); otherDownload.status = "queued"; otherDownload.downloadSource = "auto-new"; otherDownload.episode = other
        try context.save()
        XCTAssertEqual(coordinator.downloadSource(for: other, download: otherDownload), .publisher, "no new wait inside the back-off")
        XCTAssertEqual(transport.requests.count, requestsSoFar)

        clock.addTimeInterval(61)
        transport.failAll(with: nil)
        stubEpisodeKnown(downloaded: true)
        XCTAssertEqual(coordinator.downloadSource(for: other, download: otherDownload), .waiting)
    }

    func testEpisodeUnknownToServerManualUsesPublisher() async throws {
        transport.on("GET", "/get_episode_id_ep_name", status: 404, body: Data())
        let download = try makeDownload(manual: true)
        _ = coordinator.downloadSource(for: episode, download: download)
        await settle(episode.id!)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
        XCTAssertTrue(detectRequests().isEmpty)
    }

    /// Audara often sees a new episode before the server has refreshed the feed.
    func testEpisodeUnknownToServerAutomaticWaitsForTheServerToListIt() async throws {
        transport.on("GET", "/get_episode_id_ep_name", status: 404, body: Data())
        let download = try makeDownload(manual: false)
        download.queuedAt = clock
        _ = coordinator.downloadSource(for: episode, download: download)
        await settle(episode.id!)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
        XCTAssertTrue(resumed.isEmpty)

        // The server has since picked the episode up and downloaded it.
        stubEpisodeKnown(downloaded: true)
        clock.addTimeInterval(2 * 60)
        await coordinator.recheckWaiting()
        XCTAssertEqual(resumed, [episode.id!])
        guard case .server = coordinator.downloadSource(for: episode, download: download) else {
            return XCTFail("expected the server's copy")
        }
    }

    func testEpisodeNeverListedByServerFallsBackAfterTwentyMinutes() async throws {
        transport.on("GET", "/get_episode_id_ep_name", status: 404, body: Data())
        let download = try makeDownload(manual: false)
        download.queuedAt = clock
        _ = coordinator.downloadSource(for: episode, download: download)
        await settle(episode.id!)

        clock.addTimeInterval(21 * 60)
        await coordinator.recheckWaiting()
        XCTAssertEqual(resumed, [episode.id!])
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
    }

    /// The app was suspended past the deadline while the server fetched the file.
    func testExpiredWaitTakesOneLastLookAndUsesTheServerCopy() async throws {
        stubEpisodeKnown(downloaded: false)
        transport.on("POST", "/detect_ads", json: [:])
        let download = try makeDownload(manual: false)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
        await settle(episode.id!)

        stubEpisodeKnown(downloaded: true)
        clock.addTimeInterval(3 * 60 * 60)
        await coordinator.recheckWaiting()
        XCTAssertEqual(resumed, [episode.id!])
        guard case .server = coordinator.downloadSource(for: episode, download: download) else {
            return XCTFail("expected the server's copy")
        }
    }

    func testDetectionUnavailableUsesPublisher() async throws {
        stubEpisodeKnown(downloaded: false)
        transport.on("POST", "/detect_ads", status: 503, body: Data())
        let download = try makeDownload(manual: false)
        _ = coordinator.downloadSource(for: episode, download: download)
        await settle(episode.id!)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
    }

    func testSwitchOffAndNotConnectedUsePublisherWithoutAnyRequest() throws {
        let download = try makeDownload(manual: false)
        showLink.skipAdsEnabled = false
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
        showLink.skipAdsEnabled = true
        try store.signOut()
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testServerCopyFailureRetriesWithPublisher() async throws {
        stubEpisodeKnown(downloaded: true)
        let download = try makeDownload(manual: false)
        _ = coordinator.downloadSource(for: episode, download: download)
        await settle(episode.id!)

        // The server's copy failed (404, unreachable...): the download manager re-queues it with
        // retryCount > 0, and the retry must use the publisher's URL.
        download.retryCount = 1
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
        // Later automatic attempts start fresh (retryCount reset); a stale decision is gone.
        download.retryCount = 0
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
    }

    func testTurningSwitchOffReleasesWaitingDownload() async throws {
        stubEpisodeKnown(downloaded: false)
        transport.on("POST", "/detect_ads", json: [:])
        let download = try makeDownload(manual: false)
        _ = coordinator.downloadSource(for: episode, download: download)
        await settle(episode.id!)
        XCTAssertTrue(resumed.isEmpty)

        coordinator.setSkipAds(false, for: podcast)
        XCTAssertEqual(resumed, [episode.id!])
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
        XCTAssertGreaterThan(rangesChanged, 0)
    }

    // MARK: Secrets

    func testStreamURLNeverReachesStoredOrLoggedStrings() async throws {
        stubEpisodeKnown(downloaded: true)
        let download = try makeDownload(manual: false)
        _ = coordinator.downloadSource(for: episode, download: download)
        await settle(episode.id!)
        guard case .server(let url) = coordinator.downloadSource(for: episode, download: download) else {
            return XCTFail("expected the server's copy")
        }
        XCTAssertTrue(url.absoluteString.contains(secret), "the URL itself carries the key")
        XCTAssertFalse(PinePodsRedactor.redact(url).contains(secret))

        // A failure message that echoes the URL is redacted before it is stored.
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                            userInfo: [NSLocalizedDescriptionKey: "Request to \(url.absoluteString) timed out"])
        PodcastDownloadManager.applyFailureState(to: download, error: error, isRetryable: true, cooldown: 60)
        XCTAssertFalse(download.lastError?.contains(secret) ?? false)

        coordinator.downloadFinished(episode: episode, fromServer: true)
        try context.save()

        // Nothing persisted on any of the rows mentions the key.
        var strings: [String] = []
        for object in [download, episode, episode.pinepodsLink, showLink] as [NSManagedObject?] {
            guard let object else { continue }
            for (name, _) in object.entity.attributesByName {
                if let value = object.value(forKey: name) as? String { strings.append(value) }
            }
        }
        XCTAssertFalse(strings.contains { $0.contains(secret) })
    }

    // MARK: After a download

    func testDownloadFromServerFlagsServerCopyAndFromPublisherClearsIt() throws {
        coordinator.downloadFinished(episode: episode, fromServer: true)
        XCTAssertEqual(episode.pinepodsLink?.localFileIsServerCopy, true)

        coordinator.downloadFinished(episode: episode, fromServer: false)
        XCTAssertEqual(episode.pinepodsLink?.localFileIsServerCopy, false)
        XCTAssertNil(episode.pinepodsLink?.adSegmentsJSON)
    }

    func testPublisherDownloadCreatesNoLink() {
        coordinator.downloadFinished(episode: episode, fromServer: false)
        XCTAssertNil(episode.pinepodsLink)
    }

    // MARK: Marks

    private func fixtureTransport(_ name: String) throws {
        transport.on("GET", "/episode_skip_segments", body: try PinePodsFixtures.data(name, in: self))
    }

    func testRefreshMarksStoresNormalisedRangesAndTheyFitTheServerCopy() async throws {
        let link = try makeLink()
        link.localFileIsServerCopy = true
        episode.localFileURL = "Podcasts/ep.mp3"
        try context.save()
        try fixtureTransport("episode_skip_segments.json")

        await coordinator.refreshMarks(episodeObjectID: episode.objectID)
        XCTAssertEqual(link.adAudioDownloadState, "match")
        XCTAssertEqual(link.adAnalyzedDuration, 1666.429, accuracy: 0.001)
        XCTAssertNotNil(link.adMarksFetchedAt)
        let ranges = coordinator.usableRanges(for: episode, assetDuration: nil)
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges.first, AdRange(start: 59.96, end: 123.64))

        // The same marks are never applied to a different cut of the episode.
        link.localFileIsServerCopy = false
        XCTAssertTrue(coordinator.usableRanges(for: episode, assetDuration: 1539).isEmpty)
        XCTAssertEqual(coordinator.usableRanges(for: episode, assetDuration: 1667).count, 2)

        // Disconnect-like state: the switch off stops skipping at once.
        link.localFileIsServerCopy = true
        showLink.skipAdsEnabled = false
        XCTAssertTrue(coordinator.usableRanges(for: episode, assetDuration: 1666).isEmpty)
    }

    func testMismatchStateIsNotUsableOnTheServerCopyFlagAlone() throws {
        let link = try makeLink()
        link.localFileIsServerCopy = true
        link.adAudioDownloadState = "mismatch"
        link.adAnalyzedDuration = 1666
        link.adSegmentsJSON = String(data: try JSONEncoder().encode([AdRange(start: 10, end: 40)]), encoding: .utf8)
        episode.localFileURL = "Podcasts/ep.mp3"
        XCTAssertTrue(coordinator.usableRanges(for: episode, assetDuration: 1539).isEmpty)
    }

    func testNoMarksYetAsksForDetectionOnceAndStaysPending() async throws {
        let link = try makeLink()
        link.localFileIsServerCopy = true
        episode.localFileURL = "Podcasts/ep.mp3"
        try context.save()
        try fixtureTransport("episode_skip_segments_none.json")
        transport.on("POST", "/detect_ads", json: [:])

        await coordinator.refreshMarks(episodeObjectID: episode.objectID)
        XCTAssertNil(link.adSegmentsJSON, "no analysis yet: still pending")
        XCTAssertEqual(detectRequests().count, 1)
        XCTAssertEqual(transport.body(of: detectRequests()[0])["download_first"] as? Bool, false)

        clock.addTimeInterval(300)
        await coordinator.refreshMarks(episodeObjectID: episode.objectID)
        XCTAssertEqual(detectRequests().count, 1, "asked once only")
    }

    func testPendingMarksAreRecheckedForAtMostADay() async throws {
        let link = try makeLink()
        link.localFileIsServerCopy = true
        link.adDetectionRequestedAt = clock
        episode.localFileURL = "Podcasts/ep.mp3"
        try context.save()
        try fixtureTransport("episode_skip_segments_none.json")

        clock.addTimeInterval(3 * 60)
        await coordinator.recheckPendingMarks()
        XCTAssertEqual(transport.requests(path: "/episode_skip_segments").count, 1)

        clock.addTimeInterval(30)
        await coordinator.recheckPendingMarks()
        XCTAssertEqual(transport.requests(path: "/episode_skip_segments").count, 1, "throttled to about every two minutes")

        clock.addTimeInterval(25 * 3600)
        await coordinator.recheckPendingMarks()
        XCTAssertEqual(transport.requests(path: "/episode_skip_segments").count, 1, "gave up after 24 hours")
    }

    func testMarksAreClearedWhenTheLocalFileGoesAway() async throws {
        let link = try makeLink()
        link.localFileIsServerCopy = true
        link.adAudioDownloadState = "match"
        link.adAnalyzedDuration = 1666
        link.adSegmentsJSON = "[{\"start\":10,\"end\":40}]"
        episode.localFileURL = "Podcasts/ep.mp3"
        try context.save()
        coordinator.activate()

        episode.localFileURL = nil
        try context.save()
        for _ in 0..<40 where link.localFileIsServerCopy { try await Task.sleep(for: .milliseconds(50)) }

        XCTAssertFalse(link.localFileIsServerCopy)
        XCTAssertNil(link.adSegmentsJSON)
        XCTAssertNil(link.adAudioDownloadState)
        XCTAssertEqual(link.adAnalyzedDuration, 0)
        XCTAssertGreaterThan(rangesChanged, 0)
    }

    // MARK: Switches

    func testSkipAdsAvailabilityNeedsConnectionMatchAndReadyServer() throws {
        XCTAssertTrue(coordinator.isAvailable(for: podcast))
        store.adRemovalReady = false
        XCTAssertFalse(coordinator.isAvailable(for: podcast))
        store.adRemovalReady = true
        let unmatched = PinePodsTestLibrary.makePodcast(context, feed: "https://feeds.example.com/other", title: "Other")
        XCTAssertFalse(coordinator.isAvailable(for: unmatched))
        try store.signOut()
        XCTAssertFalse(coordinator.isAvailable(for: podcast))
    }

    func testShowRowsAreSortedAndToggleable() throws {
        let second = PinePodsTestLibrary.makePodcast(context, feed: "https://feeds.example.com/a", title: "A Show")
        let link = PinePodsPodcastLink(context: context)
        link.connectionID = conn; link.remotePodcastID = 8; link.podcast = second
        try context.save()

        var rows = coordinator.showRows()
        XCTAssertEqual(rows.map(\.title), ["A Show", "The Show"])
        XCTAssertEqual(rows.map(\.enabled), [false, true])
        coordinator.setSkipAds(true, podcastID: rows[0].id)
        rows = coordinator.showRows()
        XCTAssertEqual(rows.map(\.enabled), [true, true])
    }

    func testRefreshAIStatusCachesReadyFlag() async throws {
        store.adRemovalReady = false
        transport.on("GET", "/ai_status", json: ["available": true, "transcription_ready": true, "ad_removal_ready": true, "downloads_enabled": true])
        await coordinator.refreshAIStatus(force: true)
        XCTAssertTrue(store.adRemovalReady)
        transport.on("GET", "/ai_status", json: ["available": false, "ad_removal_ready": false])
        await coordinator.refreshAIStatus(force: true)
        XCTAssertFalse(store.adRemovalReady)
        // A failure keeps the last known value.
        transport.failAll(with: URLError(.notConnectedToInternet))
        store.adRemovalReady = true
        await coordinator.refreshAIStatus(force: true)
        XCTAssertTrue(store.adRemovalReady)
    }
}
