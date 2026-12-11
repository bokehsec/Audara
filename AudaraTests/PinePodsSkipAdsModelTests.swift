import XCTest
import CoreData
@testable import Audara

/// The "Skip Ads" model: master switch, chosen playlists (built-in, smart, manual), the
/// per-playlist limit, migration from the old On Deck switch, and the status counts.
@MainActor
final class PinePodsSkipAdsModelTests: XCTestCase {
    private var persistence: PersistenceController!
    private var context: NSManagedObjectContext!
    private var store: PinePodsAccountStore!
    private var transport: PinePodsStubTransport!
    private var coordinator: PinePodsAdSkipCoordinator!
    private var service: PlaylistService!
    private var podcast: Podcast!
    private var showLink: PinePodsPodcastLink!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let conn = "conn-1"
    private let ranges = [AdRange(start: 60, end: 120)]
    private let onDeckID = PinePodsAdSkipCoordinator.onDeckIdentifier

    override func setUp() async throws {
        persistence = PersistenceController(inMemory: true)
        context = persistence.viewContext
        store = PinePodsAccountStore(defaults: UserDefaults(suiteName: "PPM-\(UUID().uuidString)")!,
                                     secrets: StorytellerAPIClientTests.MemorySecrets())
        try store.save(PinePodsAccount(connectionID: conn, serverURL: "http://pp:8040", userID: 2, addedAt: Date(), serverVersion: nil), apiKey: "SECRET-KEY")
        store.adRemovalReady = true
        transport = PinePodsStubTransport()
        coordinator = makeCoordinator(defaults: freshDefaults(migrated: true))
        service = PlaylistService(viewContext: context)

        podcast = PinePodsTestLibrary.makePodcast(context)
        showLink = PinePodsPodcastLink(context: context)
        showLink.connectionID = conn
        showLink.remotePodcastID = 7
        showLink.skipAdsEnabled = false
        showLink.podcast = podcast
        try context.save()
    }

    override func tearDown() async throws {
        coordinator.deactivate()
        AudioManager.shared.adSkipRangesProvider = nil
        coordinator = nil; service = nil; podcast = nil; showLink = nil; context = nil; persistence = nil
    }

    // MARK: Helpers

    private func freshDefaults(migrated: Bool) -> UserDefaults {
        let defaults = UserDefaults(suiteName: "PPMD-\(UUID().uuidString)")!
        if migrated { defaults.set(true, forKey: PinePodsAdSkipCoordinator.migrationKey) }
        return defaults
    }

    private func makeCoordinator(defaults: UserDefaults) -> PinePodsAdSkipCoordinator {
        let made = PinePodsAdSkipCoordinator(context: context, accounts: store,
                                             connection: PinePodsConnectionService(store: store, transport: transport),
                                             defaults: defaults)
        made.now = { [unowned self] in self.clock }
        made.isNetworkAvailable = { true }
        made.isAppActive = { true }
        made.resumeDownload = { _ in }
        made.playbackRangesChanged = {}
        made.watchRangesChanged = {}
        made.currentEpisodeID = { nil }
        return made
    }

    @discardableResult
    private func makeEpisode(_ n: Int, downloaded: Bool = true, in show: Podcast? = nil) -> Episode {
        let e = PinePodsTestLibrary.makeEpisode(
            context, in: show ?? podcast, title: "Ep \(n)", url: "https://cdn.example.com/\(n).mp3",
            pubDate: Date().addingTimeInterval(-Double(n) * 3600))
        if downloaded { e.localFileURL = "Podcasts/ep\(n).mp3" }
        return e
    }

    private func makeServerCopy(_ e: Episode, marks: [AdRange]?, remoteID: Int64 = 100) throws -> PinePodsEpisodeLink {
        let link = PinePodsEpisodeLink(context: context)
        link.connectionID = conn
        link.remoteEpisodeID = remoteID
        link.episode = e
        link.localFileIsServerCopy = true
        link.adAudioDownloadState = "match"
        link.adAnalyzedDuration = 1800
        if let marks { link.adSegmentsJSON = String(data: try JSONEncoder().encode(marks), encoding: .utf8) }
        try context.save()
        return link
    }

    private func stubServer(downloaded: Bool) {
        transport.on("GET", "/get_episode_id_ep_name", body: Data("100".utf8))
        transport.on("POST", "/get_episode_metadata", json: ["episode": ["episodeid": 100, "is_downloaded": downloaded]])
        transport.on("POST", "/detect_ads", json: [:])
    }

    private func makeDownload(_ e: Episode) throws -> Download {
        let download = Download(context: context)
        download.id = UUID()
        download.status = "queued"
        download.downloadSource = "auto-cache"
        download.episode = e
        try context.save()
        return download
    }

    private func manualPlaylist(_ title: String, episodes: [Episode]) throws -> Playlist {
        let playlist = try service.createPlaylist(title: title)
        _ = try service.addEpisodes(episodes, to: playlist)
        return playlist
    }

    private func identifier(_ playlist: Playlist) -> String { PinePodsPlaylistLookup.identifier(for: playlist)! }

    // MARK: Master switch

    func testMasterOffStopsAcquisitionRangesBadgesAndDetection() async throws {
        let episode = makeEpisode(1)
        showLink.skipAdsEnabled = true
        _ = try makeServerCopy(episode, marks: ranges)
        stubServer(downloaded: false)
        coordinator.defaults.set(true, forKey: PinePodsAdSkipCoordinator.masterSwitchKey)
        XCTAssertEqual(coordinator.usableRanges(for: episode, assetDuration: nil), ranges)
        XCTAssertEqual(coordinator.badgeState(for: episode), .ready)
        XCTAssertTrue(coordinator.isEligible(episode))

        coordinator.setSkipAdsOn(false)
        XCTAssertFalse(coordinator.isSkipAdsOn)
        XCTAssertTrue(coordinator.usableRanges(for: episode, assetDuration: nil).isEmpty)
        XCTAssertEqual(coordinator.badgeState(for: episode), .none)
        XCTAssertFalse(coordinator.isEligible(episode))
        XCTAssertFalse(coordinator.isEnabled(for: podcast))

        // No server-copy download and no detection request for a fresh episode.
        let fresh = makeEpisode(2, downloaded: false)
        let download = try makeDownload(fresh)
        XCTAssertEqual(coordinator.downloadSource(for: fresh, download: download), .publisher)
        let publisherCopy = makeEpisode(3)
        _ = publisherCopy
        await coordinator.runUpgradePass(force: true)
        XCTAssertTrue(transport.requests.isEmpty, "off means no requests at all")
        // Nothing was deleted.
        XCTAssertTrue(episode.pinepodsLink?.localFileIsServerCopy ?? false)
        XCTAssertNotNil(episode.pinepodsLink?.adSegmentsJSON)
        XCTAssertTrue(showLink.skipAdsEnabled)

        // Back on: skipping returns for the files that are still server copies.
        coordinator.setSkipAdsOn(true)
        XCTAssertEqual(coordinator.usableRanges(for: episode, assetDuration: nil), ranges)
        XCTAssertEqual(coordinator.badgeState(for: episode), .ready)
        XCTAssertTrue(coordinator.isEnabled(for: podcast))
    }

    func testMasterOffSendsEmptyRangesToThePlayerAndWatch() {
        var player = 0, watch = 0
        coordinator.playbackRangesChanged = { player += 1 }
        coordinator.watchRangesChanged = { watch += 1 }
        coordinator.defaults.set(true, forKey: PinePodsAdSkipCoordinator.masterSwitchKey)
        coordinator.setSkipAdsOn(false)
        XCTAssertEqual(player, 1)
        XCTAssertEqual(watch, 1)
    }

    func testMasterOffReleasesWaitingDownloads() async throws {
        showLink.skipAdsEnabled = true
        coordinator.defaults.set(true, forKey: PinePodsAdSkipCoordinator.masterSwitchKey)
        stubServer(downloaded: false)
        var resumed: [UUID] = []
        coordinator.resumeDownload = { resumed.append($0) }
        let fresh = makeEpisode(2, downloaded: false)
        let download = try makeDownload(fresh)
        XCTAssertEqual(coordinator.downloadSource(for: fresh, download: download), .waiting)
        await coordinator.awaitPreparation(of: fresh.id!)
        XCTAssertTrue(resumed.isEmpty)
        coordinator.setSkipAdsOn(false)
        XCTAssertEqual(resumed, [fresh.id!])
    }

    // MARK: Choosing turns the master on

    func testChoosingAPlaylistOrShowTurnsTheMasterOn() throws {
        XCTAssertFalse(coordinator.isSkipAdsOn)
        coordinator.setPlaylist(onDeckID, chosen: true)
        XCTAssertTrue(coordinator.isSkipAdsOn)
        XCTAssertEqual(coordinator.chosenPlaylistIDs, [onDeckID])

        coordinator.setSkipAdsOn(false)
        coordinator.setSkipAds(true, for: podcast)
        XCTAssertTrue(coordinator.isSkipAdsOn)
        XCTAssertTrue(showLink.skipAdsEnabled)

        // A show that is already on, chosen again from its menu while the master is off.
        coordinator.setSkipAdsOn(false)
        coordinator.setSkipAds(true, for: podcast)
        XCTAssertTrue(coordinator.isSkipAdsOn)

        // The playlist menu item.
        coordinator.setSkipAdsOn(false)
        let playlist = try manualPlaylist("Commute", episodes: [makeEpisode(1)])
        coordinator.setSkipAds(true, in: playlist)
        XCTAssertTrue(coordinator.isSkipAdsOn)
        XCTAssertTrue(coordinator.isSkippingAds(in: playlist))
        coordinator.setSkipAds(false, in: playlist)
        XCTAssertFalse(coordinator.isSkippingAds(in: playlist))
    }

    // MARK: Chosen playlists drive coverage

    func testManualPlaylistCoversItsFirstEpisodesInDisplayOrder() throws {
        let episodes = (1...7).map { makeEpisode($0) }
        // Displayed in reverse of creation order.
        let playlist = try manualPlaylist("Commute", episodes: episodes.reversed())
        coordinator.setPlaylist(identifier(playlist), chosen: true)
        XCTAssertEqual(coordinator.episodesPerPlaylist, 15)
        XCTAssertTrue(episodes.allSatisfy { coordinator.isEligible($0) })

        coordinator.setEpisodesPerPlaylist(5)
        XCTAssertEqual(coordinator.episodesPerPlaylist, 5)
        let covered = episodes.filter { coordinator.isEligible($0) }
        XCTAssertEqual(Set(covered.map(\.id)), Set(episodes.reversed().prefix(5).map(\.id)), "the first five as the playlist shows them")
        XCTAssertFalse(coordinator.isEligible(episodes[0]))   // last in the playlist
    }

    func testLimitChoicesAreFixed() {
        XCTAssertEqual(PinePodsAdSkipCoordinator.playlistLimitChoices, [5, 15, 30, 50])
        coordinator.setEpisodesPerPlaylist(30)
        XCTAssertEqual(coordinator.episodesPerPlaylist, 30)
        coordinator.setEpisodesPerPlaylist(7)   // not a choice
        XCTAssertEqual(coordinator.episodesPerPlaylist, 30)
    }

    func testPlayedEpisodesDoNotTakeASlot() throws {
        let played = makeEpisode(1)
        played.isPlayed = true
        let unplayed = makeEpisode(2)
        let playlist = try manualPlaylist("Mix", episodes: [played, unplayed])
        coordinator.setPlaylist(identifier(playlist), chosen: true)
        XCTAssertFalse(coordinator.isEligible(played))
        XCTAssertTrue(coordinator.isEligible(unplayed))
    }

    func testUserSmartPlaylistCoversItsEpisodes() throws {
        let episodes = (1...3).map { makeEpisode($0) }
        let smart = try service.createSmartPlaylist(title: "Everything", definition: .onDeckAllShowsDefinition())
        try context.save()
        coordinator.setPlaylist(identifier(smart), chosen: true)
        XCTAssertTrue(episodes.allSatisfy { coordinator.isEligible($0) })
        let other = makeEpisode(9)
        other.isPlayed = true
        XCTAssertFalse(coordinator.isEligible(other))
    }

    func testBuiltInPlaylistCoversItsEpisodes() throws {
        let defaults = freshDefaults(migrated: true)
        try service.seedDefaultSmartPlaylistsIfNeeded(defaults: defaults)
        let episodes = (1...3).map { makeEpisode($0) }
        try context.save()
        coordinator.setPlaylist(onDeckID, chosen: true)
        XCTAssertTrue(episodes.allSatisfy { coordinator.isEligible($0) })

        let choices = coordinator.playlistChoicesProvider()
        XCTAssertEqual(choices.prefix(4).map(\.isBuiltIn), [true, true, true, true], "built-in first")
        XCTAssertEqual(choices.first?.id, "system:newEpisodes")
        XCTAssertTrue(choices.contains { $0.id == onDeckID && $0.title == "On Deck" })
    }

    func testIdentifiersAreStableAcrossRelaunch() throws {
        let playlist = try manualPlaylist("Commute", episodes: [makeEpisode(1)])
        let id = identifier(playlist)
        XCTAssertEqual(id, "playlist:\(playlist.id!.uuidString)")
        coordinator.setPlaylist(id, chosen: true)
        let reborn = makeCoordinator(defaults: coordinator.defaults)
        XCTAssertEqual(reborn.chosenPlaylistIDs, [id])
        XCTAssertTrue(reborn.isEligible(playlist.orderedItems[0].episode!))
        XCTAssertEqual(reborn.chosenPlaylists().map(\.title), ["Commute"])
    }

    func testShowSwitchStillMeansEveryEpisode() {
        let episode = makeEpisode(1)
        coordinator.setSkipAdsOn(true)
        XCTAssertFalse(coordinator.isEligible(episode))
        coordinator.setSkipAds(true, for: podcast)
        XCTAssertTrue(coordinator.isEligible(episode))
    }

    func testDeletedPlaylistsAreDroppedBuiltInOnesAreKept() throws {
        let playlist = try manualPlaylist("Commute", episodes: [makeEpisode(1)])
        let id = identifier(playlist)
        coordinator.setPlaylist(onDeckID, chosen: true)   // not seeded in this store
        coordinator.setPlaylist(id, chosen: true)
        XCTAssertEqual(coordinator.chosenPlaylistIDs, [onDeckID, id])

        try service.delete(playlist)
        let titles = coordinator.chosenPlaylists().map(\.id)
        XCTAssertEqual(titles, [onDeckID])
        XCTAssertEqual(coordinator.chosenPlaylistIDs, [onDeckID], "the stored list no longer holds the deleted one")
        XCTAssertTrue(coordinator.chosenPlaylists().allSatisfy { !$0.title.isEmpty })

        // Unknown identifiers go too.
        coordinator.defaults.set([onDeckID, "playlist:\(UUID().uuidString)", "garbage"], forKey: PinePodsAdSkipCoordinator.chosenPlaylistsKey)
        coordinator.refreshCoverage()
        XCTAssertEqual(coordinator.chosenPlaylistIDs, [onDeckID])
    }

    func testAnEpisodeLeavingThePlaylistKeepsItsRangesButNotNewWork() async throws {
        let episode = makeEpisode(1)
        _ = try makeServerCopy(episode, marks: ranges)
        let playlist = try manualPlaylist("Commute", episodes: [episode])
        coordinator.setPlaylist(identifier(playlist), chosen: true)
        XCTAssertEqual(coordinator.usableRanges(for: episode, assetDuration: nil), ranges)
        try service.remove(playlist.orderedItems[0])
        coordinator.refreshCoverage()
        XCTAssertFalse(coordinator.isEligible(episode))
        XCTAssertEqual(coordinator.usableRanges(for: episode, assetDuration: nil), ranges)
    }

    func testPlaylistCoverageDrivesTheUpgradePassWithTheLimit() async throws {
        stubServer(downloaded: false)
        let episodes = (1...8).map { makeEpisode($0) }
        let playlist = try manualPlaylist("Commute", episodes: episodes)
        coordinator.setPlaylist(identifier(playlist), chosen: true)
        coordinator.setEpisodesPerPlaylist(5)
        await coordinator.runUpgradePass(force: true)
        XCTAssertEqual(transport.requests(path: "/detect_ads").count, 5)
    }

    func testTwoPlaylistsCoverTheUnionOnce() async throws {
        let shared = makeEpisode(1)
        let a = try manualPlaylist("A", episodes: [shared, makeEpisode(2)])
        let b = try manualPlaylist("B", episodes: [shared, makeEpisode(3)])
        coordinator.setPlaylist(identifier(a), chosen: true)
        coordinator.setPlaylist(identifier(b), chosen: true)
        stubServer(downloaded: false)
        await coordinator.runUpgradePass(force: true)
        XCTAssertEqual(transport.requests(path: "/detect_ads").count, 3)
    }

    // MARK: Migration

    func testMigrationConnectedWithoutTheOldKeyTurnsOnWithOnDeck() {
        let defaults = freshDefaults(migrated: false)
        let migrated = makeCoordinator(defaults: defaults)
        XCTAssertTrue(migrated.isSkipAdsOn)
        XCTAssertEqual(migrated.chosenPlaylistIDs, [onDeckID])
        XCTAssertTrue(defaults.bool(forKey: PinePodsAdSkipCoordinator.migrationKey))
    }

    func testMigrationConnectedWithTheOldKeyOnTurnsOnWithOnDeck() {
        let defaults = freshDefaults(migrated: false)
        defaults.set(true, forKey: PinePodsAdSkipCoordinator.legacyOnDeckKey)
        let migrated = makeCoordinator(defaults: defaults)
        XCTAssertTrue(migrated.isSkipAdsOn)
        XCTAssertEqual(migrated.chosenPlaylistIDs, [onDeckID])
    }

    func testMigrationConnectedWithTheOldKeyOffTurnsOnWithNoPlaylists() {
        let defaults = freshDefaults(migrated: false)
        defaults.set(false, forKey: PinePodsAdSkipCoordinator.legacyOnDeckKey)
        let migrated = makeCoordinator(defaults: defaults)
        XCTAssertTrue(migrated.isSkipAdsOn)
        XCTAssertTrue(migrated.chosenPlaylistIDs.isEmpty)
        XCTAssertNil(defaults.object(forKey: PinePodsAdSkipCoordinator.legacyOnDeckKey), "the old key is gone")
    }

    func testMigrationNotConnectedStaysOffAndLaterConnectionsStartOff() throws {
        try store.signOut()
        let defaults = freshDefaults(migrated: false)
        let first = makeCoordinator(defaults: defaults)
        XCTAssertFalse(first.isSkipAdsOn)
        XCTAssertTrue(first.chosenPlaylistIDs.isEmpty)

        // Connecting later, then relaunching: no second migration turns anything on.
        try store.save(PinePodsAccount(connectionID: conn, serverURL: "http://pp:8040", userID: 2, addedAt: Date(), serverVersion: nil), apiKey: "K")
        let second = makeCoordinator(defaults: defaults)
        XCTAssertFalse(second.isSkipAdsOn)
        XCTAssertTrue(second.chosenPlaylistIDs.isEmpty)
    }

    func testMigrationRunsOnlyOnce() {
        let defaults = freshDefaults(migrated: false)
        let first = makeCoordinator(defaults: defaults)
        first.setSkipAdsOn(false)
        first.setPlaylist(onDeckID, chosen: false)
        let second = makeCoordinator(defaults: defaults)
        XCTAssertFalse(second.isSkipAdsOn)
        XCTAssertTrue(second.chosenPlaylistIDs.isEmpty)
    }

    // MARK: First-time prompt

    func testStartWithOnDeckIsOfferedOnce() {
        XCTAssertFalse(coordinator.takeOnDeckStartOffer(), "off: nothing to offer")
        coordinator.setSkipAdsOn(true)
        XCTAssertTrue(coordinator.takeOnDeckStartOffer())
        XCTAssertFalse(coordinator.takeOnDeckStartOffer(), "asked once")

        let other = makeCoordinator(defaults: freshDefaults(migrated: true))
        other.setPlaylist(onDeckID, chosen: true)
        XCTAssertFalse(other.takeOnDeckStartOffer(), "something is already chosen")
    }

    // MARK: Status

    func testStatusSummaryText() {
        XCTAssertEqual(PinePodsCoverageStatus().summary, "Nothing yet")
        XCTAssertEqual(PinePodsCoverageStatus(ready: 12, checking: 3, failed: 1).summary,
                       "12 ready · 3 checking · 1 couldn't be checked")
        XCTAssertEqual(PinePodsCoverageStatus(ready: 2, checking: 0, failed: 0).summary, "2 ready")
        XCTAssertEqual(PinePodsCoverageStatus(ready: 0, checking: 4, failed: 1).summary, "4 checking · 1 couldn't be checked")
    }

    func testStatusCountsReadyCheckingAndGivenUp() throws {
        let ready = makeEpisode(1)
        let noAds = makeEpisode(2)
        let checking = makeEpisode(3)
        let givenUp = makeEpisode(4)
        let untouched = makeEpisode(5)
        _ = try makeServerCopy(ready, marks: ranges, remoteID: 101)
        _ = try makeServerCopy(noAds, marks: [], remoteID: 102)
        _ = try makeServerCopy(checking, marks: nil, remoteID: 103)
        checking.pinepodsLink?.adDetectionRequestedAt = clock
        let old = repositoryLink(for: givenUp, remoteID: 104)
        old.adDetectionRequestedAt = clock.addingTimeInterval(-30 * 60)   // asked 30 minutes ago, never answered
        let playlist = try manualPlaylist("Commute", episodes: [ready, noAds, checking, givenUp, untouched])
        try context.save()
        coordinator.setPlaylist(identifier(playlist), chosen: true)

        let status = coordinator.coverageStatus()
        XCTAssertEqual(status, PinePodsCoverageStatus(ready: 2, checking: 1, failed: 1))
        XCTAssertEqual(status.summary, "2 ready · 1 checking · 1 couldn't be checked")

        // Master off: nothing is counted.
        coordinator.setSkipAdsOn(false)
        XCTAssertTrue(coordinator.coverageStatus().isEmpty)
    }

    func testStatusIncludesEpisodesOfSwitchedOnShowsThatHaveAServerCopy() throws {
        let episode = makeEpisode(1)
        _ = try makeServerCopy(episode, marks: ranges)
        coordinator.setSkipAds(true, for: podcast)
        XCTAssertEqual(coordinator.coverageStatus(), PinePodsCoverageStatus(ready: 1, checking: 0, failed: 0))
    }

    func testMarksGiveUpCountsAsCouldntBeChecked() throws {
        let episode = makeEpisode(1)
        let link = try makeServerCopy(episode, marks: nil)
        link.adDetectionRequestedAt = clock
        coordinator.setSkipAds(true, for: podcast)
        XCTAssertEqual(coordinator.coverageStatus(), PinePodsCoverageStatus(ready: 0, checking: 1, failed: 0))
        clock.addTimeInterval(25 * 3600)
        XCTAssertEqual(coordinator.coverageStatus(), PinePodsCoverageStatus(ready: 0, checking: 0, failed: 1))
    }

    private func repositoryLink(for episode: Episode, remoteID: Int64) -> PinePodsEpisodeLink {
        let link = PinePodsEpisodeLink(context: context)
        link.connectionID = conn
        link.remoteEpisodeID = remoteID
        link.episode = episode
        return link
    }

    // MARK: No account

    func testNoAccountMeansNoWork() async throws {
        try store.signOut()
        let episode = makeEpisode(1)
        let playlist = try manualPlaylist("Commute", episodes: [episode])
        var calls = 0
        let idle = makeCoordinator(defaults: freshDefaults(migrated: false))
        idle.playlistEpisodesProvider = { _ in calls += 1; return [] }
        XCTAssertFalse(idle.isSkipAdsOn)
        idle.homeDidRefresh()
        await idle.runUpgradePass(force: true)
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertEqual(idle.badgeState(for: episode), .none)
        XCTAssertFalse(idle.isSkippingAds(in: playlist))
        XCTAssertFalse(idle.canChoosePlaylists)
    }
}
