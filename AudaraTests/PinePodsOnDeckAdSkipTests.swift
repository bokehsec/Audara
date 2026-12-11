import XCTest
import CoreData
@testable import Audara

/// Playlist coverage (On Deck is the chosen playlist here): eligibility, badges, and moving
/// downloaded covered episodes to the server's copy.
@MainActor
final class PinePodsOnDeckAdSkipTests: XCTestCase {
    private var persistence: PersistenceController!
    private var context: NSManagedObjectContext!
    private var store: PinePodsAccountStore!
    private var transport: PinePodsStubTransport!
    private var coordinator: PinePodsAdSkipCoordinator!
    private var podcast: Podcast!
    private var showLink: PinePodsPodcastLink!
    private var episode: Episode!
    private var onDeck: [Episode] = []
    private var otherPlaylists: [String: [Episode]] = [:]
    private let onDeckID = PinePodsAdSkipCoordinator.onDeckIdentifier
    private var playingID: UUID?
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var online = true
    private var resumed: [UUID] = []
    private var downloaded: [URL] = []
    private var installed: [UUID] = []
    private var replacedOnWatch: [UUID] = []
    private var downloadShouldFail = false
    private var downloadDelay: Duration = .milliseconds(0)
    private var afterDownload: (() -> Void)?
    private var networkAllowed = true
    private var forgotten: [UUID] = []
    private var pendingDir: URL!
    private let conn = "conn-1"
    private let ranges = [AdRange(start: 60, end: 120)]

    override func setUp() async throws {
        persistence = PersistenceController(inMemory: true)
        context = persistence.viewContext
        store = PinePodsAccountStore(defaults: UserDefaults(suiteName: "PPOD-\(UUID().uuidString)")!,
                                     secrets: StorytellerAPIClientTests.MemorySecrets())
        try store.save(PinePodsAccount(connectionID: conn, serverURL: "http://pp:8040", userID: 2, addedAt: Date(), serverVersion: nil), apiKey: "SECRET-KEY")
        store.adRemovalReady = true
        transport = PinePodsStubTransport()
        // The state a migrated account has: master on, On Deck chosen.
        let defaults = UserDefaults(suiteName: "PPODS-\(UUID().uuidString)")!
        defaults.set(true, forKey: PinePodsAdSkipCoordinator.migrationKey)
        defaults.set(true, forKey: PinePodsAdSkipCoordinator.masterSwitchKey)
        defaults.set([PinePodsAdSkipCoordinator.onDeckIdentifier], forKey: PinePodsAdSkipCoordinator.chosenPlaylistsKey)
        coordinator = PinePodsAdSkipCoordinator(context: context, accounts: store,
                                                connection: PinePodsConnectionService(store: store, transport: transport),
                                                defaults: defaults)
        coordinator.now = { [unowned self] in self.clock }
        coordinator.isNetworkAvailable = { [unowned self] in self.online }
        coordinator.isAppActive = { true }
        coordinator.resumeDownload = { [unowned self] in self.resumed.append($0) }
        coordinator.playbackRangesChanged = {}
        coordinator.watchRangesChanged = {}
        coordinator.playlistEpisodesProvider = { [unowned self] id in
            id == self.onDeckID ? self.onDeck : self.otherPlaylists[id]
        }
        coordinator.currentEpisodeID = { [unowned self] in self.playingID }
        coordinator.watchFileReplaced = { [unowned self] in self.replacedOnWatch.append($0.id!) }
        coordinator.serverCopyDownloader = { [unowned self] _ in
            if downloadDelay > .zero { try await Task.sleep(for: downloadDelay) }
            if downloadShouldFail { throw URLError(.networkConnectionLost) }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID().uuidString).mp3")
            try Data(repeating: 1, count: 2048).write(to: url)
            downloaded.append(url)
            afterDownload?()
            return url
        }
        pendingDir = FileManager.default.temporaryDirectory.appendingPathComponent("pending-\(UUID().uuidString)")
        coordinator.pendingDirectory = pendingDir
        coordinator.upgradeNetworkAllowed = { [unowned self] in self.networkAllowed }
        coordinator.watchCopyForgotten = { [unowned self] in self.forgotten.append($0) }
        coordinator.installServerCopy = { [unowned self] _, episode in
            installed.append(episode.id!)
            return "Podcasts/server-\(episode.id!.uuidString).mp3"
        }

        podcast = PinePodsTestLibrary.makePodcast(context)
        showLink = PinePodsPodcastLink(context: context)
        showLink.connectionID = conn
        showLink.remotePodcastID = 7
        showLink.skipAdsEnabled = false
        showLink.podcast = podcast
        episode = makeEpisode(1)
        onDeck = [episode]
        try context.save()
    }

    override func tearDown() async throws {
        coordinator.deactivate()
        try? FileManager.default.removeItem(at: pendingDir)
        AudioManager.shared.adSkipRangesProvider = nil
        coordinator = nil; episode = nil; podcast = nil; showLink = nil; context = nil; persistence = nil
    }

    // MARK: Helpers

    private func makeEpisode(_ n: Int, downloaded: Bool = true) -> Episode {
        let e = PinePodsTestLibrary.makeEpisode(context, in: podcast, title: "Ep \(n)", url: "https://cdn.example.com/\(n).mp3")
        if downloaded { e.localFileURL = "Podcasts/ep\(n).mp3" }
        return e
    }

    private func makeServerCopy(_ e: Episode, marks: [AdRange]?) throws -> PinePodsEpisodeLink {
        let link = PinePodsEpisodeLink(context: context)
        link.connectionID = conn
        link.remoteEpisodeID = 100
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

    private func detectRequests() -> [URLRequest] { transport.requests(path: "/detect_ads") }

    private func makeDownload(_ e: Episode) throws -> Download {
        let download = Download(context: context)
        download.id = UUID()
        download.status = "queued"
        download.downloadSource = "auto-cache"
        download.episode = e
        try context.save()
        return download
    }

    private func setOnDeck(_ chosen: Bool) { coordinator.setPlaylist(onDeckID, chosen: chosen) }

    // MARK: Switch default

    func testPlaylistChoiceIsStoredAndToggles() {
        XCTAssertTrue(coordinator.isPlaylistChosen(onDeckID))
        setOnDeck(false)
        XCTAssertFalse(coordinator.isPlaylistChosen(onDeckID))
        XCTAssertTrue(coordinator.chosenPlaylistIDs.isEmpty)
    }

    // MARK: Eligibility

    func testEligibilityShowSwitchOnDeckSwitchOrNeither() {
        // Neither: show off, On Deck switch off.
        setOnDeck(false)
        XCTAssertFalse(coordinator.isEligible(episode))
        // Show switch only: eligible even when not in On Deck.
        showLink.skipAdsEnabled = true
        onDeck = []
        coordinator.refreshCoverage()
        XCTAssertTrue(coordinator.isEligible(episode))
        // On Deck switch only: eligible while in On Deck, not otherwise.
        showLink.skipAdsEnabled = false
        setOnDeck(true)
        XCTAssertFalse(coordinator.isEligible(episode))
        onDeck = [episode]
        coordinator.refreshCoverage()
        XCTAssertTrue(coordinator.isEligible(episode))
    }

    func testUnmatchedShowOrOtherAccountIsNeverEligible() {
        showLink.connectionID = "other"
        XCTAssertFalse(coordinator.isEligible(episode))
        context.delete(showLink)
        XCTAssertFalse(coordinator.isEligible(episode))
    }

    func testOnDeckEpisodeOfASwitchedOffShowDownloadsFromTheServer() async throws {
        stubServer(downloaded: true)
        let download = try makeDownload(episode)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .waiting)
        await coordinator.awaitPreparation(of: episode.id!)
        guard case .server = coordinator.downloadSource(for: episode, download: download) else {
            return XCTFail("expected the server's copy")
        }
    }

    func testEpisodeOutsideOnDeckOfASwitchedOffShowDownloadsFromThePublisher() throws {
        onDeck = []
        coordinator.refreshCoverage()
        let download = try makeDownload(episode)
        XCTAssertEqual(coordinator.downloadSource(for: episode, download: download), .publisher)
    }

    // MARK: Ranges and the On Deck switch

    func testRangesFollowEitherSwitchAndTurningOnDeckOffStopsOnDeckOnlyEpisodes() throws {
        _ = try makeServerCopy(episode, marks: ranges)
        XCTAssertEqual(coordinator.usableRanges(for: episode, assetDuration: nil), ranges)
        // Leaving On Deck mid-listen does not stop skipping while the switch is on.
        onDeck = []
        coordinator.refreshCoverage()
        XCTAssertEqual(coordinator.usableRanges(for: episode, assetDuration: nil), ranges)
        // The switch off stops it for an episode only eligible through On Deck.
        setOnDeck(false)
        XCTAssertTrue(coordinator.usableRanges(for: episode, assetDuration: nil).isEmpty)
        // A show switch keeps it.
        showLink.skipAdsEnabled = true
        XCTAssertEqual(coordinator.usableRanges(for: episode, assetDuration: nil), ranges)
    }

    func testTurningOnDeckOffReleasesWaitingDownloadsOfOnDeckOnlyEpisodes() async throws {
        stubServer(downloaded: false)
        let fresh = makeEpisode(2, downloaded: false)
        onDeck = [fresh]
        coordinator.refreshCoverage()
        let download = try makeDownload(fresh)
        XCTAssertEqual(coordinator.downloadSource(for: fresh, download: download), .waiting)
        await coordinator.awaitPreparation(of: fresh.id!)
        XCTAssertTrue(resumed.isEmpty)
        XCTAssertEqual(coordinator.badgeState(for: fresh), .checking)

        setOnDeck(false)
        XCTAssertEqual(resumed, [fresh.id!])
        XCTAssertEqual(coordinator.badgeState(for: fresh), .none)
    }

    // MARK: Badges

    func testBadgeStates() async throws {
        // Publisher copy, nothing going on: none. (The first read loads On Deck on the next turn.)
        XCTAssertEqual(coordinator.badgeState(for: episode), .none)
        await Task.yield()

        // Server copy, no marks yet: checking.
        let link = try makeServerCopy(episode, marks: nil)
        XCTAssertEqual(coordinator.badgeState(for: episode), .checking)

        // Marks found: ready.
        link.adSegmentsJSON = String(data: try JSONEncoder().encode(ranges), encoding: .utf8)
        XCTAssertEqual(coordinator.badgeState(for: episode), .ready)

        // Analysed, no ads: tick.
        link.adSegmentsJSON = "[]"
        XCTAssertEqual(coordinator.badgeState(for: episode), .noAds)

        // Marks that do not fit the file: nothing to promise.
        link.adSegmentsJSON = String(data: try JSONEncoder().encode(ranges), encoding: .utf8)
        link.localFileIsServerCopy = false
        XCTAssertEqual(coordinator.badgeState(for: episode), .none)
        link.localFileIsServerCopy = true

        // Not downloaded: none.
        episode.localFileURL = nil
        XCTAssertEqual(coordinator.badgeState(for: episode), .none)
        episode.localFileURL = "Podcasts/ep1.mp3"

        // Neither switch applies: none.
        setOnDeck(false)
        XCTAssertEqual(coordinator.badgeState(for: episode), .none)
        setOnDeck(true)
        XCTAssertEqual(coordinator.badgeState(for: episode), .ready)

        // Disconnected: none.
        try store.signOut()
        XCTAssertEqual(coordinator.badgeState(for: episode), .none)
    }

    func testBadgeCheckingWhileAnUpgradeIsPending() async throws {
        stubServer(downloaded: false)
        await coordinator.runUpgradePass(force: true)
        XCTAssertEqual(coordinator.badgeState(for: episode), .checking)
        XCTAssertEqual(coordinator.badgeState(forEpisodeID: episode.id!), .checking)
        // Outside On Deck the publisher copy shows nothing.
        onDeck = []
        coordinator.refreshCoverage()
        XCTAssertEqual(coordinator.badgeState(for: episode), .none)
    }

    func testBadgeCacheFollowsRevision() async throws {
        coordinator.refreshCoverage()
        await coordinator.runUpgradePass()   // lets the pass the refresh started finish first
        let link = try makeServerCopy(episode, marks: nil)
        XCTAssertEqual(coordinator.badgeState(forEpisodeID: episode.id!), .checking)
        link.adSegmentsJSON = String(data: try JSONEncoder().encode(ranges), encoding: .utf8)
        XCTAssertEqual(coordinator.badgeState(forEpisodeID: episode.id!), .checking, "cached until something changes")
        setOnDeck(false)
        setOnDeck(true)
        XCTAssertEqual(coordinator.badgeState(forEpisodeID: episode.id!), .ready)
    }

    // MARK: Upgrade pass

    func testUpgradeAsksTheServerOnceAndNeverAgainInsideTheWindow() async throws {
        stubServer(downloaded: false)
        await coordinator.runUpgradePass(force: true)
        XCTAssertEqual(detectRequests().count, 1)
        XCTAssertEqual(transport.body(of: detectRequests()[0])["download_first"] as? Bool, true)
        XCTAssertNotNil(episode.pinepodsLink?.adDetectionRequestedAt)
        XCTAssertTrue(coordinator.pendingUpgradeIDs.contains(episode.id!))

        clock.addTimeInterval(10 * 60)
        await coordinator.runUpgradePass(force: true)
        XCTAssertEqual(detectRequests().count, 1)
        XCTAssertTrue(coordinator.pendingUpgradeIDs.contains(episode.id!), "still waiting inside the window")

        clock.addTimeInterval(11 * 60)   // past the give-up window
        await coordinator.runUpgradePass(force: true)
        XCTAssertEqual(detectRequests().count, 1, "asked once, not again")
        XCTAssertTrue(coordinator.pendingUpgradeIDs.isEmpty, "given up: the loop need not keep running")
        XCTAssertTrue(downloaded.isEmpty)
    }

    func testUpgradeSkipsTheEpisodeLoadedInThePlayerThenSwapsLater() async throws {
        stubServer(downloaded: true)
        playingID = episode.id
        await coordinator.runUpgradePass(force: true)
        await coordinator.awaitUpgrades()
        XCTAssertTrue(downloaded.isEmpty)
        XCTAssertTrue(installed.isEmpty)
        XCTAssertTrue(coordinator.pendingUpgradeIDs.contains(episode.id!), "kept for later")
        XCTAssertEqual(episode.localFileURL, "Podcasts/ep1.mp3")

        playingID = nil
        await coordinator.runUpgradePass(force: true)
        await coordinator.awaitUpgrades()
        XCTAssertEqual(installed, [episode.id!])
        XCTAssertEqual(episode.localFileURL, "Podcasts/server-\(episode.id!.uuidString).mp3")
        XCTAssertTrue(episode.pinepodsLink?.localFileIsServerCopy ?? false)
        XCTAssertNil(episode.pinepodsLink?.adSegmentsJSON, "old marks cleared; fresh ones are fetched")
        XCTAssertEqual(replacedOnWatch, [episode.id!])
        XCTAssertTrue(coordinator.pendingUpgradeIDs.isEmpty)
    }

    func testFileIsSwappedOnlyAfterTheDownloadCompletes() async throws {
        stubServer(downloaded: true)
        downloadShouldFail = true
        await coordinator.runUpgradePass(force: true)
        await coordinator.awaitUpgrades()
        XCTAssertTrue(installed.isEmpty, "a failed download never touches the old file")
        XCTAssertEqual(episode.localFileURL, "Podcasts/ep1.mp3")
        XCTAssertFalse(episode.pinepodsLink?.localFileIsServerCopy ?? false)
        XCTAssertTrue(replacedOnWatch.isEmpty)

        // A failure is not retried straight away.
        downloadShouldFail = false
        clock.addTimeInterval(61)
        await coordinator.runUpgradePass()
        await coordinator.awaitUpgrades()
        XCTAssertTrue(installed.isEmpty)

        clock.addTimeInterval(11 * 60)
        await coordinator.runUpgradePass()
        await coordinator.awaitUpgrades()
        XCTAssertEqual(installed, [episode.id!])
        XCTAssertTrue(downloaded.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "temporary files are cleaned up")
    }

    func testEpisodeAlreadyOnTheServerCopyIsLeftAlone() async throws {
        _ = try makeServerCopy(episode, marks: ranges)
        stubServer(downloaded: true)
        await coordinator.runUpgradePass(force: true)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testAtMostThreeReplacementDownloadsAtOnce() async throws {
        stubServer(downloaded: true)
        let more = (2...5).map { makeEpisode($0) }
        onDeck = [episode] + more
        downloadDelay = .milliseconds(150)
        await coordinator.runUpgradePass(force: true)
        XCTAssertEqual(coordinator.upgradesInFlight, 3)
        await coordinator.awaitUpgrades()
        XCTAssertEqual(installed.count, 3)

        await coordinator.runUpgradePass(force: true)
        await coordinator.awaitUpgrades()
        XCTAssertEqual(installed.count, 5)
    }

    func testOnlyTheFirstFifteenEpisodesOfAPlaylistAreLookedAt() async throws {
        stubServer(downloaded: false)
        onDeck = [episode] + (2...20).map { makeEpisode($0) }
        await coordinator.runUpgradePass(force: true)
        XCTAssertEqual(detectRequests().count, coordinator.episodesPerPlaylist)
    }

    func testUpgradeNeedsNetworkAndRespectsTheUnreachableBackoff() async throws {
        stubServer(downloaded: false)
        online = false
        await coordinator.runUpgradePass(force: true)
        XCTAssertTrue(transport.requests.isEmpty)

        online = true
        transport.failAll(with: URLError(.cannotConnectToHost))
        await coordinator.runUpgradePass(force: true)
        let afterFailure = transport.requests.count
        XCTAssertGreaterThan(afterFailure, 0)
        XCTAssertTrue(coordinator.pendingUpgradeIDs.contains(episode.id!), "retried by the loop later")

        transport.failAll(with: nil)
        await coordinator.runUpgradePass(force: true)   // inside the 60 s backoff
        XCTAssertEqual(transport.requests.count, afterFailure)

        clock.addTimeInterval(61)
        await coordinator.runUpgradePass(force: true)
        XCTAssertGreaterThan(transport.requests.count, afterFailure)
    }

    func testNothingHappensWithoutEligibility() async throws {
        stubServer(downloaded: true)
        setOnDeck(false)
        await coordinator.runUpgradePass(force: true)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testUpgradeWaitsWhileTheWatchIsReceivingTheOldFile() async throws {
        stubServer(downloaded: true)
        let sync = episode.getOrCreateWatchSyncState(in: context)
        sync?.state = "transferring"
        sync?.shouldSync = true
        try context.save()
        await coordinator.runUpgradePass(force: true)
        await coordinator.awaitUpgrades()
        XCTAssertTrue(installed.isEmpty)
        XCTAssertTrue(coordinator.pendingUpgradeIDs.contains(episode.id!))
    }

    // MARK: Review fixes

    private func pendingFileNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: pendingDir.path)) ?? []).sorted()
    }

    func testOnDeckRouteNeedsTheAIAddOn() async throws {
        store.adRemovalReady = false
        stubServer(downloaded: true)
        _ = try makeServerCopy(episode, marks: ranges)
        // No On Deck eligibility, ranges or badge without the add-on.
        XCTAssertFalse(coordinator.isEligible(episode))
        XCTAssertTrue(coordinator.usableRanges(for: episode, assetDuration: nil).isEmpty)
        XCTAssertEqual(coordinator.badgeState(for: episode), .none)
        // No waiting download and no detectAds call.
        let fresh = makeEpisode(2, downloaded: false)
        onDeck = [fresh]
        coordinator.refreshCoverage()
        let download = try makeDownload(fresh)
        XCTAssertEqual(coordinator.downloadSource(for: fresh, download: download), .publisher)
        await coordinator.runUpgradePass(force: true)
        XCTAssertTrue(detectRequests().isEmpty)
        XCTAssertTrue(coordinator.pendingUpgradeIDs.isEmpty)
        // The show-switch route keeps its behaviour.
        showLink.skipAdsEnabled = true
        XCTAssertEqual(coordinator.usableRanges(for: episode, assetDuration: nil), ranges)
        // Ready again: back on.
        showLink.skipAdsEnabled = false
        store.adRemovalReady = true
        XCTAssertEqual(coordinator.usableRanges(for: episode, assetDuration: nil), ranges)
    }

    func testUpgradeDownloadsFollowTheCellularPolicy() async throws {
        stubServer(downloaded: true)
        networkAllowed = false
        await coordinator.runUpgradePass(force: true)
        await coordinator.awaitUpgrades()
        XCTAssertTrue(downloaded.isEmpty)
        XCTAssertTrue(installed.isEmpty)
        XCTAssertTrue(coordinator.pendingUpgradeIDs.contains(episode.id!), "waits for Wi-Fi")

        networkAllowed = true
        await coordinator.runUpgradePass(force: true)
        await coordinator.awaitUpgrades()
        XCTAssertEqual(installed, [episode.id!])
    }

    func testFinishedDownloadIsKeptAndInstalledLaterWithoutDownloadingAgain() async throws {
        stubServer(downloaded: true)
        afterDownload = { [unowned self] in self.playingID = self.episode.id }   // loaded while downloading
        await coordinator.runUpgradePass(force: true)
        await coordinator.awaitUpgrades()
        XCTAssertEqual(downloaded.count, 1)
        XCTAssertTrue(installed.isEmpty)
        XCTAssertEqual(pendingFileNames().count, 1, "kept outside tmp")
        XCTAssertTrue(pendingFileNames()[0].hasPrefix("\(episode.id!.uuidString)-100."))

        afterDownload = nil
        playingID = nil
        networkAllowed = false   // installing needs no network
        await coordinator.runUpgradePass(force: true)
        await coordinator.awaitUpgrades()
        XCTAssertEqual(downloaded.count, 1, "no second download")
        XCTAssertEqual(installed, [episode.id!])
        XCTAssertTrue(pendingFileNames().isEmpty, "removed once installed")
    }

    func testPendingFilesGoWhenNotWantedOnDeactivateOrOld() async throws {
        stubServer(downloaded: true)
        afterDownload = { [unowned self] in self.playingID = self.episode.id }
        await coordinator.runUpgradePass(force: true)
        await coordinator.awaitUpgrades()
        XCTAssertEqual(pendingFileNames().count, 1)

        // Server-side id changed: the file no longer fits and is swept.
        episode.pinepodsLink?.remoteEpisodeID = 555
        coordinator.sweepPendingFiles()
        XCTAssertTrue(pendingFileNames().isEmpty)

        // Not wanted any more (switch off).
        episode.pinepodsLink?.remoteEpisodeID = 100
        try FileManager.default.createDirectory(at: pendingDir, withIntermediateDirectories: true)
        let file = pendingDir.appendingPathComponent("\(episode.id!.uuidString)-100.download")
        try Data(repeating: 2, count: 8).write(to: file)
        setOnDeck(false)
        XCTAssertTrue(pendingFileNames().isEmpty)
        setOnDeck(true)

        // Older than two days at activation.
        try Data(repeating: 2, count: 8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: clock.addingTimeInterval(-3 * 86_400)], ofItemAtPath: file.path)
        coordinator.removeOldPendingFiles()
        XCTAssertTrue(pendingFileNames().isEmpty)

        // Deactivate removes them all.
        try Data(repeating: 2, count: 8).write(to: file)
        coordinator.deactivate()
        XCTAssertTrue(pendingFileNames().isEmpty)
    }

    func testANewDownloadForgetsWhatTheWatchHolds() throws {
        coordinator.downloadFinished(episode: episode, fromServer: false)
        XCTAssertEqual(forgotten, [episode.id!])
    }

    func testRemovingTheLocalFileForgetsWhatTheWatchHolds() async throws {
        _ = try makeServerCopy(episode, marks: ranges)
        coordinator.activate()
        episode.localFileURL = nil
        try context.save()
        await Task.yield(); await Task.yield()
        coordinator.clearMarksForRemovedFiles()
        XCTAssertTrue(forgotten.contains(episode.id!))
    }
}
