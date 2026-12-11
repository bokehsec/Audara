import XCTest
import CoreData
@testable import Audara

@MainActor
final class PinePodsSyncTests: XCTestCase {
    private var persistence: PersistenceController!
    private var context: NSManagedObjectContext!
    private var store: PinePodsAccountStore!
    private var transport: PinePodsStubTransport!
    private var bridge: PinePodsSyncBridge!
    private var engine: PinePodsSyncEngine { bridge.engine }
    private var podcast: Podcast!
    private var episode: Episode!
    private var playback: PinePodsPlaybackContext = .idle
    private var playedCalls = 0
    private var unplayedCalls = 0
    private var seeks: [Double] = []

    private let conn = "conn-1"

    override func setUp() async throws {
        persistence = PersistenceController(inMemory: true)
        context = persistence.viewContext
        store = PinePodsAccountStore(defaults: UserDefaults(suiteName: "PPSync-\(UUID().uuidString)")!,
                                     secrets: StorytellerAPIClientTests.MemorySecrets())
        try store.save(PinePodsAccount(connectionID: conn, serverURL: "http://pp:8040", userID: 2, addedAt: Date(), serverVersion: nil), apiKey: "KEY")
        transport = PinePodsStubTransport()
        bridge = PinePodsSyncBridge(context: context, accounts: store,
                                    connection: PinePodsConnectionService(store: store, transport: transport))
        engine.playbackContext = { [unowned self] _ in self.playback }
        engine.livePosition = { _ in nil }
        engine.seekLoaded = { [unowned self] in self.seeks.append($0) }
        engine.episodeChanged = {}
        engine.markPlayed = { [unowned self] episode in
            self.playedCalls += 1
            episode.isPlayed = true; episode.currentTime = 0
            try self.context.save()
        }
        engine.markUnplayed = { [unowned self] episode in
            self.unplayedCalls += 1
            episode.isPlayed = false
            try self.context.save()
        }
        bridge.isPlaying = { [unowned self] _ in self.playback == .playing }

        podcast = PinePodsTestLibrary.makePodcast(context)
        episode = PinePodsTestLibrary.makeEpisode(context, in: podcast)
        let showLink = PinePodsPodcastLink(context: context)
        showLink.connectionID = conn
        showLink.remotePodcastID = 7
        showLink.podcast = podcast
        try context.save()
    }

    override func tearDown() async throws {
        bridge = nil; episode = nil; podcast = nil; context = nil; persistence = nil
    }

    // MARK: Helpers

    @discardableResult
    private func makeLink(remoteID: Int64 = 100, baseline: PinePodsPlayState? = PinePodsPlayState(played: false, position: 0), needsPush: Bool = true) throws -> PinePodsEpisodeLink {
        let link = PinePodsEpisodeLink(context: context)
        link.connectionID = conn
        link.remoteEpisodeID = remoteID
        link.episode = episode
        if let baseline {
            link.hasSyncedBaseline = true
            link.syncedPlayed = baseline.played
            link.syncedPosition = baseline.position
        }
        link.needsPush = needsPush
        link.localChangedAt = Date()
        try context.save()
        return link
    }

    private func stubWrites() {
        transport.on("POST", "/record_listen_duration", json: ["detail": "ok"])
        transport.on("POST", "/mark_episode_completed", json: ["detail": "ok"])
        transport.on("POST", "/mark_episode_uncompleted", json: ["detail": "ok"])
    }

    private func historyRow(id: Int, listen: Double, completed: Bool = false, date: String = "2026-12-08T22:25:51") -> [String: Any] {
        ["episodeid": id, "episodetitle": "Episode One", "episodeurl": "https://cdn.example.com/1.mp3",
         "episodepubdate": "2027-01-15T08:00:00", "episodeduration": 1800, "listenduration": listen,
         "listendate": date, "completed": completed, "podcastname": "The Show"]
    }

    private func stubShows() {
        transport.on("GET", "/return_pods/2", json: ["pods": [["podcastid": 7, "podcastname": "The Show", "feedurl": "http://FEEDS.example.com/show/"]]])
    }

    // MARK: Push semantics against the fake server

    func testPlayedPushesMarkCompleted() async throws {
        stubWrites()
        let link = try makeLink()
        episode.isPlayed = true; episode.currentTime = 0
        try context.save()
        let outcome = await engine.sync(mode: .pushOnly)
        XCTAssertEqual(outcome.pushed, 1)
        XCTAssertEqual(transport.paths, ["mark_episode_completed"])
        XCTAssertEqual(transport.body(of: transport.requests[0])["episode_id"] as? Int, 100)
        XCTAssertFalse(link.needsPush)
        XCTAssertTrue(link.syncedPlayed)
    }

    func testUnplayedAfterSyncedPlayedUncompletesThenRecordsPosition() async throws {
        stubWrites()
        let link = try makeLink(baseline: PinePodsPlayState(played: true, position: 0))
        episode.isPlayed = false; episode.currentTime = 120
        try context.save()
        _ = await engine.sync(mode: .pushOnly)
        XCTAssertEqual(transport.paths, ["mark_episode_uncompleted", "record_listen_duration"])
        XCTAssertEqual(transport.body(of: transport.requests[1])["listen_duration"] as? Double, 120)
        XCTAssertFalse(link.syncedPlayed)
        XCTAssertEqual(link.syncedPosition, 120)
    }

    func testUnplayedAtZeroOnlyUncompletes() async throws {
        stubWrites()
        try makeLink(baseline: PinePodsPlayState(played: true, position: 0))
        episode.isPlayed = false; episode.currentTime = 0
        try context.save()
        _ = await engine.sync(mode: .pushOnly)
        XCTAssertEqual(transport.paths, ["mark_episode_uncompleted"])
    }

    func testPositionPushSendsDurationAndUpdatesBaseline() async throws {
        stubWrites()
        let link = try makeLink()
        episode.currentTime = 450
        try context.save()
        _ = await engine.sync(mode: .pushOnly)
        let body = transport.body(of: transport.requests[0])
        XCTAssertEqual(body["listen_duration"] as? Double, 450)
        XCTAssertEqual(body["episode_duration"] as? Double, 1800)
        XCTAssertEqual(link.syncedPosition, 450)
        XCTAssertFalse(link.needsPush)
        XCTAssertNotNil(link.lastSyncedAt)
    }

    func testPositionWithinToleranceOfBaselineSendsNothing() async throws {
        stubWrites()
        let link = try makeLink(baseline: PinePodsPlayState(played: false, position: 100))
        episode.currentTime = 101.5
        try context.save()
        _ = await engine.sync(mode: .pushOnly)
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertFalse(link.needsPush)
    }

    func testPushUsesLivePositionWhilePlaying() async throws {
        stubWrites()
        try makeLink()
        engine.livePosition = { _ in 777 }
        playback = .playing
        _ = await engine.sync(mode: .pushOnly)
        XCTAssertEqual(transport.body(of: transport.requests[0])["listen_duration"] as? Double, 777)
    }

    // MARK: Failures

    func testOfflineKeepsPendingAndBacksOff() async throws {
        stubWrites()
        let link = try makeLink()
        episode.currentTime = 300
        try context.save()
        transport.failAll(with: URLError(.notConnectedToInternet))
        let outcome = await engine.sync(mode: .pushOnly)
        XCTAssertTrue(outcome.failed)
        XCTAssertFalse(outcome.needsAttention)
        XCTAssertTrue(link.needsPush)
        XCTAssertEqual(link.pushAttempts, 1)
        XCTAssertNotNil(link.nextPushAttemptAt)
        XCTAssertNotNil(engine.nextRetryAt)
        XCTAssertFalse(store.needsAttention)

        // Within the backoff window an ordinary pass sends nothing; Sync Now retries immediately.
        transport.failAll(with: nil)
        let before = transport.requests.count
        _ = await engine.sync(mode: .pushOnly)
        XCTAssertEqual(transport.requests.count, before)
        _ = await engine.sync(mode: .pushOnly, ignoreBackoff: true)
        XCTAssertEqual(transport.requests.count, before + 1)
        XCTAssertFalse(link.needsPush)
    }

    func testServerErrorBacksOff() async throws {
        transport.on("POST", "/record_listen_duration", status: 503, json: ["error": "down"])
        let link = try makeLink()
        episode.currentTime = 300
        try context.save()
        let outcome = await engine.sync(mode: .pushOnly)
        XCTAssertTrue(outcome.failed)
        XCTAssertTrue(link.needsPush)
        XCTAssertEqual(link.pushAttempts, 1)
    }

    func testRejectedKeyNeedsAttentionAndKeepsPending() async throws {
        transport.on("POST", "/record_listen_duration", status: 401, json: ["error": "key"])
        let link = try makeLink()
        episode.currentTime = 300
        try context.save()
        let outcome = await engine.sync(mode: .pushOnly)
        XCTAssertTrue(outcome.needsAttention)
        XCTAssertTrue(store.needsAttention)
        XCTAssertTrue(link.needsPush)
        bridge.refreshStatus()
        XCTAssertEqual(bridge.status.pendingChanges, 1)
        XCTAssertTrue(bridge.status.needsAttention)
    }

    func testEpisodeNotFoundDropsTheLink() async throws {
        transport.on("POST", "/record_listen_duration", status: 404, json: ["error": "gone"])
        try makeLink()
        episode.currentTime = 300
        try context.save()
        _ = await engine.sync(mode: .pushOnly)
        XCTAssertNil(episode.pinepodsLink)
    }

    // MARK: Resolution

    func testUnresolvedEpisodeIsResolvedByURLThenMergedAndPushed() async throws {
        stubWrites()
        transport.on("GET", "/get_episode_id_ep_name", body: Data("555".utf8))
        transport.on("POST", "/get_episode_metadata", json: ["episode": ["episodeid": 555, "listenduration": 0, "completed": false, "episodeduration": 1800]])
        let link = try makeLink(remoteID: 0, baseline: nil)
        episode.currentTime = 240
        try context.save()
        _ = await engine.sync(mode: .pushOnly)
        XCTAssertEqual(link.remoteEpisodeID, 555)
        XCTAssertEqual(transport.paths, ["get_episode_id_ep_name", "get_episode_metadata", "record_listen_duration"])
        XCTAssertEqual(transport.body(of: transport.requests[2])["episode_id"] as? Int, 555)
        XCTAssertTrue(link.hasSyncedBaseline)
        XCTAssertFalse(link.needsPush)
    }

    func testUnmatchedEpisodeRetriesNoMoreThanOncePerDay() async throws {
        transport.on("GET", "/get_episode_id_ep_name", status: 404, json: ["error": "no"])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        let link = try makeLink(remoteID: 0, baseline: nil)
        _ = await engine.sync(mode: .pushOnly)
        let firstCount = transport.requests.count
        XCTAssertEqual(transport.paths, ["get_episode_id_ep_name", "podcast_episodes"])
        XCTAssertEqual(try XCTUnwrap(link.nextPushAttemptAt).timeIntervalSinceNow, 24 * 3600, accuracy: 60)
        bridge.refreshStatus()
        XCTAssertEqual(bridge.status.pendingChanges, 0)

        _ = await engine.sync(mode: .pushOnly, ignoreBackoff: true)
        XCTAssertEqual(transport.requests.count, firstCount, "no retry before a day has passed")
    }

    func testSearchFallbackResolvesByTitleAndDay() async throws {
        stubWrites()
        transport.on("GET", "/get_episode_id_ep_name", status: 404, json: ["error": "no"])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [
            ["Episodeid": 321, "Episodetitle": "Episode One", "Episodepubdate": PinePodsDate.format(episode.pubDate ?? Date()),
             "Episodeurl": "https://redirect.example/1.mp3", "Completed": false]
        ], "total": 1])
        transport.on("POST", "/get_episode_metadata", json: ["episode": ["episodeid": 321, "listenduration": 0, "completed": false]])
        let link = try makeLink(remoteID: 0, baseline: nil)
        episode.currentTime = 90
        try context.save()
        _ = await engine.sync(mode: .pushOnly)
        XCTAssertEqual(link.remoteEpisodeID, 321)
        XCTAssertTrue(transport.paths.contains("record_listen_duration"))
        let search = URLComponents(url: transport.requests(path: "/podcast_episodes")[0].url!, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(search.first { $0.name == "search" }?.value, "Episode One")
    }

    // MARK: Pull and apply

    func testPullMatchesShowsAndAppliesLargerRemotePositionOnFirstSync() async throws {
        stubShows()
        transport.on("GET", "/user_history/2", json: ["data": [historyRow(id: 900, listen: 600)], "total": 1])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        podcast.feedURL = "https://feeds.example.com/show"
        podcast.pinepodsLink.map(context.delete)
        try context.save()

        let outcome = await engine.sync(mode: .incremental)
        XCTAssertEqual(outcome.applied, 1)
        XCTAssertEqual(podcast.pinepodsLink?.remotePodcastID, 7)
        XCTAssertEqual(store.remoteShowCount, 1)
        XCTAssertEqual(episode.currentTime, 600)
        let link = try XCTUnwrap(episode.pinepodsLink)
        XCTAssertEqual(link.remoteEpisodeID, 900)
        XCTAssertTrue(link.hasSyncedBaseline)
        XCTAssertEqual(link.syncedPosition, 600)
        XCTAssertFalse(link.needsPush)
        XCTAssertNotNil(store.lastSyncAt)
    }

    func testRemotePlayedIsAppliedThroughTheService() async throws {
        stubShows()
        transport.on("GET", "/user_history/2", json: ["data": [historyRow(id: 900, listen: 1800, completed: true)], "total": 1])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        episode.currentTime = 50
        try context.save()
        _ = await engine.sync(mode: .incremental)
        XCTAssertEqual(playedCalls, 1)
        XCTAssertTrue(episode.isPlayed)
        XCTAssertEqual(episode.pinepodsLink?.syncedPlayed, true)
        XCTAssertEqual(episode.pinepodsLink?.needsPush, false)
    }

    func testRemoteUnplayedIsAppliedThroughTheService() async throws {
        stubShows()
        transport.on("GET", "/user_history/2", json: ["data": [historyRow(id: 900, listen: 300)], "total": 1])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        try makeLink(remoteID: 900, baseline: PinePodsPlayState(played: true, position: 0), needsPush: false)
        episode.isPlayed = true; episode.currentTime = 0
        try context.save()
        _ = await engine.sync(mode: .incremental)
        XCTAssertEqual(unplayedCalls, 1)
        XCTAssertFalse(episode.isPlayed)
        XCTAssertEqual(episode.currentTime, 300)
    }

    func testRemotePositionIsClampedToDuration() async throws {
        stubShows()
        transport.on("GET", "/user_history/2", json: ["data": [historyRow(id: 900, listen: 99_999)], "total": 1])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        _ = await engine.sync(mode: .incremental)
        XCTAssertEqual(episode.currentTime, 1800)
    }

    func testPlayingEpisodeIsNeverMovedByTheServer() async throws {
        stubShows()
        transport.on("GET", "/user_history/2", json: ["data": [historyRow(id: 900, listen: 1500)], "total": 1])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        stubWrites()
        playback = .playing
        episode.currentTime = 40
        try context.save()
        _ = await engine.sync(mode: .incremental)
        XCTAssertEqual(episode.currentTime, 40)
        XCTAssertTrue(seeks.isEmpty)
        // The listener's spot goes to the server instead.
        XCTAssertEqual(transport.body(of: transport.requests(path: "/record_listen_duration")[0])["listen_duration"] as? Double, 40)
    }

    func testLoadedPausedEpisodeIsSoughtNotOverwritten() async throws {
        stubShows()
        transport.on("GET", "/user_history/2", json: ["data": [historyRow(id: 900, listen: 700)], "total": 1])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        playback = .loaded
        _ = await engine.sync(mode: .incremental)
        XCTAssertEqual(episode.currentTime, 700)
        XCTAssertEqual(seeks, [700])
    }

    func testBothChangedUsesListenDateOfTheServer() async throws {
        stubShows()
        stubWrites()
        transport.on("POST", "/get_episode_metadata", json: ["episode": ["episodeid": 900]])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        let link = try makeLink(remoteID: 900, baseline: PinePodsPlayState(played: false, position: 100))
        link.localChangedAt = Date(timeIntervalSince1970: 1_000)
        episode.currentTime = 300
        try context.save()

        // Server listen is newer than the local change: server wins.
        transport.on("GET", "/user_history/2", json: ["data": [historyRow(id: 900, listen: 800, date: "2026-12-08T22:25:51")], "total": 1])
        _ = await engine.sync(mode: .incremental)
        XCTAssertEqual(episode.currentTime, 800)
        XCTAssertFalse(link.needsPush)

        // Now the local change is newer than the server's: local wins and is pushed.
        link.localChangedAt = Date().addingTimeInterval(3600)
        link.needsPush = true
        episode.currentTime = 950
        try context.save()
        transport.on("GET", "/user_history/2", json: ["data": [historyRow(id: 900, listen: 400, date: "2026-12-08T22:25:51")], "total": 1])
        _ = await engine.sync(mode: .incremental)
        XCTAssertEqual(episode.currentTime, 950)
        XCTAssertEqual(transport.body(of: transport.requests(path: "/record_listen_duration").last!)["listen_duration"] as? Double, 950)
    }

    func testUnmatchedHistoryRowsAreIgnoredQuietly() async throws {
        stubShows()
        transport.on("GET", "/user_history/2", json: ["data": [
            ["episodeid": 1, "episodetitle": "Stranger", "episodeurl": "https://nowhere/x.mp3", "listenduration": 99, "completed": false, "podcastname": "Other"]
        ], "total": 1])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        let outcome = await engine.sync(mode: .incremental)
        XCTAssertFalse(outcome.failed)
        XCTAssertEqual(outcome.applied, 0)
        XCTAssertNil(episode.pinepodsLink)
    }

    func testFullPassReadsInProgressAndCompletedAndSeedsLocalHistory() async throws {
        stubShows()
        stubWrites()
        transport.on("GET", "/user_history/2", json: ["data": [], "total": 0])
        let other = PinePodsTestLibrary.makeEpisode(context, in: podcast, title: "Two", url: "https://cdn.example.com/2.mp3")
        other.currentTime = 500          // in progress locally, unknown to the server
        episode.currentTime = 0
        try context.save()
        transport.on("GET", "/podcast_episodes", json: ["episodes": [
            ["Episodeid": 900, "Episodetitle": "Episode One", "Episodeurl": "https://cdn.example.com/1.mp3", "Listenduration": 1800, "Completed": true, "Episodeduration": 1800]
        ], "total": 1])
        transport.on("GET", "/get_episode_id_ep_name", body: Data("901".utf8))
        transport.on("POST", "/get_episode_metadata", json: ["episode": ["episodeid": 901, "listenduration": 0, "completed": false]])

        _ = await engine.sync(mode: .full)
        let filters = transport.requests(path: "/podcast_episodes").compactMap {
            URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "filter" }?.value
        }
        XCTAssertEqual(filters, ["in_progress", "completed"])
        XCTAssertTrue(episode.isPlayed)
        XCTAssertEqual(playedCalls, 1)
        XCTAssertEqual(other.pinepodsLink?.remoteEpisodeID, 901)
        XCTAssertEqual(transport.body(of: transport.requests(path: "/record_listen_duration")[0])["listen_duration"] as? Double, 500)
        XCTAssertNotNil(podcast.pinepodsLink?.lastFullSyncAt)
    }

    // MARK: Before playing

    func testCheckBeforePlayingTakesANewerServerSpot() async throws {
        transport.on("GET", "/get_episode_id_ep_name", body: Data("900".utf8))
        transport.on("POST", "/get_episode_metadata", json: ["episode": ["episodeid": 900, "listenduration": 840, "completed": false, "episodeduration": 1800]])
        playback = .loaded
        await engine.checkBeforePlaying(episode)
        XCTAssertEqual(episode.currentTime, 840)
        XCTAssertEqual(seeks, [840])
    }

    func testCheckBeforePlayingSkipsPlayingAndUnlinked() async throws {
        playback = .playing
        await engine.checkBeforePlaying(episode)
        XCTAssertTrue(transport.requests.isEmpty)

        playback = .idle
        podcast.pinepodsLink.map(context.delete)
        try context.save()
        await engine.checkBeforePlaying(episode)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testCheckBeforePlayingFailureLeavesPlaybackAlone() async throws {
        transport.failAll(with: URLError(.timedOut))
        episode.currentTime = 33
        try context.save()
        await engine.checkBeforePlaying(episode)
        XCTAssertEqual(episode.currentTime, 33)
    }

    // MARK: Local change capture

    private func settle() async { try? await Task.sleep(for: .milliseconds(700)) }

    func testObserverFlagsLocalChangesOnLinkedShows() async throws {
        bridge.activate()
        episode.currentTime = 123
        try context.save()
        await settle()
        let link = try XCTUnwrap(episode.pinepodsLink)
        XCTAssertTrue(link.needsPush)
        XCTAssertNotNil(link.localChangedAt)
        XCTAssertEqual(link.remoteEpisodeID, 0, "created unresolved; resolved at delivery")
    }

    func testObserverIgnoresShowsWithoutALink() async throws {
        bridge.activate()
        let stranger = PinePodsTestLibrary.makePodcast(context, feed: "https://stranger.example/feed")
        let ep = PinePodsTestLibrary.makeEpisode(context, in: stranger, url: "https://stranger.example/1.mp3")
        try context.save()
        ep.currentTime = 99
        try context.save()
        await settle()
        XCTAssertNil(ep.pinepodsLink)
    }

    func testObserverIgnoresOtherAttributeChanges() async throws {
        bridge.activate()
        episode.isFavorite = true
        episode.title = "Renamed"
        try context.save()
        await settle()
        XCTAssertNil(episode.pinepodsLink)
    }

    func testObserverDoesNothingWithoutAnAccount() async throws {
        try store.signOut()
        bridge.activate()
        episode.currentTime = 10
        try context.save()
        await settle()
        XCTAssertNil(episode.pinepodsLink)
    }

    func testSyncAppliedChangesDoNotMarkNeedsPush() async throws {
        stubShows()
        transport.on("GET", "/user_history/2", json: ["data": [historyRow(id: 900, listen: 600)], "total": 1])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        bridge.activate()
        let outcome = await engine.sync(mode: .incremental)
        XCTAssertEqual(outcome.applied, 1)
        await settle()
        let link = try XCTUnwrap(episode.pinepodsLink)
        XCTAssertFalse(link.needsPush)
        XCTAssertNil(link.localChangedAt)
        XCTAssertEqual(bridge.status.pendingChanges, 0)
    }

    func testPlayedAppliedFromTheServerDoesNotEchoBack() async throws {
        stubShows()
        transport.on("GET", "/user_history/2", json: ["data": [historyRow(id: 900, listen: 1800, completed: true)], "total": 1])
        transport.on("GET", "/podcast_episodes", json: ["episodes": [], "total": 0])
        bridge.activate()
        _ = await engine.sync(mode: .incremental)
        await settle()
        XCTAssertFalse(try XCTUnwrap(episode.pinepodsLink).needsPush)
    }

    func testChangeBackToAgreedStateClearsNeedsPush() async throws {
        let link = try makeLink(baseline: PinePodsPlayState(played: false, position: 100), needsPush: false)
        bridge.activate()
        episode.currentTime = 100.5
        try context.save()
        await settle()
        XCTAssertFalse(link.needsPush)
    }

    // MARK: Sign-out and reconnect

    func testSignOutDeletesLinksButNotLibrary() async throws {
        try makeLink()
        bridge.didSignOut()
        XCTAssertNil(episode.pinepodsLink)
        XCTAssertNil(podcast.pinepodsLink)
        XCTAssertFalse(episode.isDeleted)
        XCTAssertFalse(podcast.isDeleted)
        XCTAssertEqual(try context.count(for: PinePodsEpisodeLink.fetchRequest()), 0)
    }

    func testReconnectingToSameServerKeepsPendingWork() async throws {
        let link = try makeLink()
        let previous = try XCTUnwrap(store.account)
        let renewed = PinePodsAccount(connectionID: "conn-2", serverURL: previous.serverURL, userID: previous.userID, addedAt: Date(), serverVersion: nil)
        try store.save(renewed, apiKey: "NEWKEY")
        bridge.didConnect(previous: previous, account: renewed)
        XCTAssertEqual(link.connectionID, "conn-2")
        XCTAssertEqual(podcast.pinepodsLink?.connectionID, "conn-2")
        XCTAssertTrue(link.needsPush)
    }

    func testConnectingToADifferentServerDropsOldLinks() async throws {
        try makeLink()
        let previous = try XCTUnwrap(store.account)
        let other = PinePodsAccount(connectionID: "conn-2", serverURL: "http://elsewhere", userID: 9, addedAt: Date(), serverVersion: nil)
        try store.save(other, apiKey: "K2")
        bridge.didConnect(previous: previous, account: other)
        XCTAssertNil(episode.pinepodsLink)
        XCTAssertNil(podcast.pinepodsLink)
    }

    func testPodcastDeletionRemovesItsLinks() async throws {
        try makeLink()
        context.delete(podcast)
        try context.save()
        XCTAssertEqual(try context.count(for: PinePodsEpisodeLink.fetchRequest()), 0)
        XCTAssertEqual(try context.count(for: PinePodsPodcastLink.fetchRequest()), 0)
    }
}
