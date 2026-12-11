import XCTest
import CoreData
import WatchConnectivity
@testable import Audara

/// PP-3: ad ranges on their way to the Watch (wire format, transfer metadata, the full-map update).
@MainActor
final class WatchAdRangesSyncTests: XCTestCase {
    private var persistence: PersistenceController!
    private var context: NSManagedObjectContext!
    private var store: PinePodsAccountStore!
    private var coordinator: PinePodsAdSkipCoordinator!
    private var podcast: Podcast!
    private var episode: Episode!
    private var showLink: PinePodsPodcastLink!
    private var link: PinePodsEpisodeLink!
    private var defaults: UserDefaults!
    private var delivered: [[String: Any]] = []
    private var watchNotified = 0
    private let conn = "conn-1"
    private let ranges = [AdRange(start: 60, end: 120), AdRange(start: 900, end: 960)]

    override func setUp() async throws {
        persistence = PersistenceController(inMemory: true)
        context = persistence.viewContext
        store = PinePodsAccountStore(defaults: UserDefaults(suiteName: "WAR-\(UUID().uuidString)")!,
                                     secrets: StorytellerAPIClientTests.MemorySecrets())
        try store.save(PinePodsAccount(connectionID: conn, serverURL: "http://pp:8040", userID: 2, addedAt: Date(), serverVersion: nil), apiKey: "K")
        store.adRemovalReady = true
        // These tests are about the per-show switch; playlists have their own tests.
        let coordinatorDefaults = UserDefaults(suiteName: "WARD-\(UUID().uuidString)")!
        coordinatorDefaults.set(true, forKey: PinePodsAdSkipCoordinator.masterSwitchKey)
        coordinatorDefaults.set(true, forKey: PinePodsAdSkipCoordinator.migrationKey)
        coordinator = PinePodsAdSkipCoordinator(context: context, accounts: store,
                                                connection: PinePodsConnectionService(store: store, transport: PinePodsStubTransport()),
                                                defaults: coordinatorDefaults)
        coordinator.playbackRangesChanged = {}
        coordinator.watchRangesChanged = { [unowned self] in self.watchNotified += 1 }
        defaults = UserDefaults(suiteName: "WAS-\(UUID().uuidString)")!

        podcast = PinePodsTestLibrary.makePodcast(context)
        episode = PinePodsTestLibrary.makeEpisode(context, in: podcast)
        episode.localFileURL = "Podcasts/ep.mp3"
        showLink = PinePodsPodcastLink(context: context)
        showLink.connectionID = conn
        showLink.remotePodcastID = 7
        showLink.skipAdsEnabled = true
        showLink.podcast = podcast
        link = PinePodsEpisodeLink(context: context)
        link.connectionID = conn
        link.remoteEpisodeID = 100
        link.episode = episode
        link.localFileIsServerCopy = true
        link.adAudioDownloadState = "match"
        link.adAnalyzedDuration = 1800
        link.adSegmentsJSON = String(data: try JSONEncoder().encode(ranges), encoding: .utf8)
        let sync = episode.getOrCreateWatchSyncState(in: context)
        sync?.shouldSync = true
        try context.save()

        // The Watch holds the server's copy of this episode.
        defaults.set([episode.id!.uuidString], forKey: WatchAdRangesSync.confirmedDefaultsKey)

        WatchAdRangesSync.rangesProvider = { [unowned self] in coordinator.usableRanges(for: $0, assetDuration: nil) }
        WatchAdRangesSync.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        WatchAdRangesSync.isWatchAvailable = { true }
        WatchAdRangesSync.deliver = { [unowned self] in delivered.append($0); return true }
    }

    override func tearDown() async throws {
        coordinator.deactivate()
        AudioManager.shared.adSkipRangesProvider = nil
        WatchAdRangesSync.rangesProvider = { PinePodsAdSkipCoordinator.shared.usableRanges(for: $0, assetDuration: nil) }
        WatchAdRangesSync.now = Date.init
        WatchAdRangesSync.resendReplacedFile = { WatchSyncCoordinator.shared.resendReplacedEpisodeFile($0) }
        WatchAdRangesSync.isWatchAvailable = { WCSession.isSupported() && WCSession.default.isPaired && WCSession.default.isWatchAppInstalled }
        coordinator = nil; episode = nil; podcast = nil; showLink = nil; link = nil; context = nil; persistence = nil
    }

    private func sentIDs(_ message: [String: Any]?) -> [String] {
        (message?["episodes"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    // MARK: Wire format

    func testCompactEncodingRoundTrips() {
        let flat = AdRangeWire.encode(ranges)
        XCTAssertEqual(flat, [60, 120, 900, 960])
        XCTAssertEqual(AdRangeWire.decode(flat), ranges)
        // Arrives as NSNumbers inside [Any] after a property-list round trip.
        XCTAssertEqual(AdRangeWire.decode(flat.map { NSNumber(value: $0) } as [Any]), ranges)
    }

    func testMalformedRangesDecodeToNothing() {
        XCTAssertTrue(AdRangeWire.decode(nil).isEmpty)
        XCTAssertTrue(AdRangeWire.decode("60,120").isEmpty)
        XCTAssertTrue(AdRangeWire.decode([60.0, 120.0, 900.0]).isEmpty)          // odd count
        XCTAssertTrue(AdRangeWire.decode([60.0, "x", 900.0, 960.0] as [Any]).isEmpty)
        XCTAssertTrue(AdRangeWire.decode([60.0, Double.nan]).isEmpty)
        XCTAssertTrue(AdRangeWire.decode([120.0, 60.0]).isEmpty)                  // reversed
        XCTAssertEqual(AdRangeWire.decode([60.0, 120.0, 100.0, 200.0]), [AdRange(start: 60, end: 200)])
    }

    func testUpdateMessageRoundTripsAndCarriesATimestamp() throws {
        let id = UUID()
        let message = AdRangeWire.updateMessage(entries: [id: ranges, UUID(): []], timestamp: 1234)
        XCTAssertEqual(message["action"] as? String, "adRangesUpdate")
        XCTAssertEqual(message["timestamp"] as? Double, 1234)
        let update = try XCTUnwrap(AdRangeWire.decodeUpdate(message))
        XCTAssertEqual(update.entries, [id: ranges])
        XCTAssertNil(AdRangeWire.decodeUpdate(["action": "adRangesUpdate", "episodes": []]))
    }

    // MARK: Transfer metadata

    func testTransferMetadataCarriesRangesForTheAnalysedCopy() {
        let metadata = WatchAdRangesSync.transferMetadata(for: episode)
        XCTAssertEqual(AdRangeWire.decode(metadata["adRanges"]), ranges)
        XCTAssertEqual(metadata["adRangesAt"] as? Double, 1_800_000_000)
    }

    func testTransferMetadataOmitsRangesWhenThereAreNone() {
        showLink.skipAdsEnabled = false
        let metadata = WatchAdRangesSync.transferMetadata(for: episode)
        XCTAssertNil(metadata["adRanges"])
        XCTAssertNotNil(metadata["adRangesAt"])
    }

    // MARK: The update after a transfer

    func testMapListsEpisodesOnTheWatchThatHaveRanges() throws {
        let message = WatchAdRangesSync.message(context: context, defaults: defaults)
        XCTAssertEqual(sentIDs(message), [episode.id!.uuidString])

        // Not on the Watch and not queued for it: not listed.
        episode.watchSyncState?.shouldSync = false
        episode.watchSyncState?.onWatch = false
        XCTAssertNil(WatchAdRangesSync.message(context: context, defaults: defaults))
    }

    func testRangesAreWithdrawnWhenTheSwitchGoesOff() {
        defaults.set(true, forKey: WatchAdRangesSync.sentNonEmptyDefaultsKey)
        coordinator.setSkipAds(false, for: podcast)
        XCTAssertEqual(watchNotified, 1)
        let message = WatchAdRangesSync.message(context: context, defaults: defaults)
        XCTAssertEqual(sentIDs(message), [])
        XCTAssertNotNil(message)
    }

    func testRangesAreWithdrawnWhenTheAccountIsDisconnected() throws {
        defaults.set(true, forKey: WatchAdRangesSync.sentNonEmptyDefaultsKey)
        try store.signOut()
        let message = WatchAdRangesSync.message(context: context, defaults: defaults)
        XCTAssertEqual(sentIDs(message), [])
        XCTAssertNotNil(message)
    }

    func testRangesAreWithdrawnWhenTheFileIsRemoved() async throws {
        defaults.set(true, forKey: WatchAdRangesSync.sentNonEmptyDefaultsKey)
        coordinator.activate()
        episode.localFileURL = nil
        try context.save()
        for _ in 0..<40 where link.adSegmentsJSON != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThanOrEqual(watchNotified, 1)
        XCTAssertNil(link.adSegmentsJSON)
        XCTAssertEqual(sentIDs(WatchAdRangesSync.message(context: context, defaults: defaults)), [])
    }

    func testNothingIsSentToAnyoneWhoNeverHadRanges() {
        showLink.skipAdsEnabled = false
        WatchAdRangesSync.sendToWatch(context: context, defaults: defaults)
        XCTAssertTrue(delivered.isEmpty)
    }

    func testEmptyMapIsSentOnceAfterANonEmptyOne() {
        WatchAdRangesSync.sendToWatch(context: context, defaults: defaults)
        XCTAssertEqual(delivered.count, 1)
        XCTAssertTrue(defaults.bool(forKey: WatchAdRangesSync.sentNonEmptyDefaultsKey))

        showLink.skipAdsEnabled = false
        WatchAdRangesSync.sendToWatch(context: context, defaults: defaults)
        XCTAssertEqual(delivered.count, 2)
        XCTAssertEqual(sentIDs(delivered[1]), [])
        XCTAssertNotNil(delivered[1]["timestamp"])

        WatchAdRangesSync.sendToWatch(context: context, defaults: defaults)
        XCTAssertEqual(delivered.count, 2, "once the Watch was told, there is nothing more to say")
    }

    func testFailedDeliveryKeepsTheFlagSoActivationRetries() {
        defaults.set(true, forKey: WatchAdRangesSync.sentNonEmptyDefaultsKey)
        showLink.skipAdsEnabled = false
        WatchAdRangesSync.deliver = { _ in false }
        WatchAdRangesSync.sendToWatch(context: context, defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: WatchAdRangesSync.sentNonEmptyDefaultsKey), "the clear is still owed")
    }

    // MARK: A replaced phone file (publisher copy on the Watch)

    func testSwappedEpisodeWhoseWatchCopyIsThePublishersGetsNoRanges() {
        WatchAdRangesSync.isWatchAvailable = { false }
        var resent: [UUID] = []
        WatchAdRangesSync.resendReplacedFile = { resent.append($0.id!) }
        // The Watch got the PUBLISHER's file: the phone file was not the server copy then.
        defaults.removeObject(forKey: WatchAdRangesSync.confirmedDefaultsKey)
        link.localFileIsServerCopy = false
        WatchAdRangesSync.noteTransferStarted(episode, defaults: defaults)
        WatchAdRangesSync.noteWatchConfirmed(episodeID: episode.id!, defaults: defaults)
        XCTAssertFalse(WatchAdRangesSync.watchHoldsServerCopy(episode.id!, defaults: defaults))

        // The phone swaps in the server's copy, with marks.
        link.localFileIsServerCopy = true
        WatchAdRangesSync.episodeFileReplaced(episode, defaults: defaults)
        XCTAssertEqual(resent, [episode.id!], "the new file is queued for the Watch")

        XCTAssertFalse(coordinator.usableRanges(for: episode, assetDuration: nil).isEmpty, "the phone itself skips")
        XCTAssertTrue(WatchAdRangesSync.entries(context: context, defaults: defaults).isEmpty)
        defaults.set(true, forKey: WatchAdRangesSync.sentNonEmptyDefaultsKey)
        XCTAssertEqual(sentIDs(WatchAdRangesSync.message(context: context, defaults: defaults)), [])
        // The transfer of the new file carries ranges with the file itself.
        XCTAssertNotNil(WatchAdRangesSync.transferMetadata(for: episode)["adRanges"])

        // Once the Watch confirms the new file, ranges follow.
        WatchAdRangesSync.noteTransferStarted(episode, defaults: defaults)
        WatchAdRangesSync.noteWatchConfirmed(episodeID: episode.id!, defaults: defaults)
        XCTAssertEqual(sentIDs(WatchAdRangesSync.message(context: context, defaults: defaults)), [episode.id!.uuidString])
    }

    func testAFailedTransferOfTheNewFileKeepsRangesWithheld() {
        WatchAdRangesSync.isWatchAvailable = { false }
        WatchAdRangesSync.resendReplacedFile = { _ in }
        defaults.removeObject(forKey: WatchAdRangesSync.confirmedDefaultsKey)
        WatchAdRangesSync.noteTransferStarted(episode, defaults: defaults)   // started, never confirmed
        XCTAssertTrue(WatchAdRangesSync.entries(context: context, defaults: defaults).isEmpty)
    }

    // MARK: Stale "Watch has the server copy" state

    func testForgettingTheWatchCopyClearsConfirmedAndInFlight() {
        WatchAdRangesSync.isWatchAvailable = { false }
        let id = episode.id!
        defaults.set([id.uuidString], forKey: WatchAdRangesSync.confirmedDefaultsKey)
        defaults.set([id.uuidString], forKey: WatchAdRangesSync.inFlightDefaultsKey)
        WatchAdRangesSync.forgetWatchCopy(episodeID: id, defaults: defaults)
        XCTAssertFalse(WatchAdRangesSync.watchHoldsServerCopy(id, defaults: defaults))
        XCTAssertEqual(defaults.stringArray(forKey: WatchAdRangesSync.inFlightDefaultsKey) ?? [], [])
        XCTAssertTrue(WatchAdRangesSync.entries(context: context, defaults: defaults).isEmpty)
    }

    func testConfirmationPromotesOnlyWhenFileSizesMatch() {
        WatchAdRangesSync.isWatchAvailable = { false }
        let id = episode.id!
        defaults.removeObject(forKey: WatchAdRangesSync.confirmedDefaultsKey)

        WatchAdRangesSync.noteTransferStarted(episode, defaults: defaults)
        WatchAdRangesSync.noteWatchConfirmed(episodeID: id, reportedSize: 1000, phoneFileSize: 2000, defaults: defaults)
        XCTAssertFalse(WatchAdRangesSync.watchHoldsServerCopy(id, defaults: defaults), "a different file size is not the same copy")

        WatchAdRangesSync.noteTransferStarted(episode, defaults: defaults)
        WatchAdRangesSync.noteWatchConfirmed(episodeID: id, reportedSize: 2000, phoneFileSize: 2000, defaults: defaults)
        XCTAssertTrue(WatchAdRangesSync.watchHoldsServerCopy(id, defaults: defaults))

        // A later mismatch demotes it again.
        WatchAdRangesSync.noteTransferStarted(episode, defaults: defaults)
        WatchAdRangesSync.noteWatchConfirmed(episodeID: id, reportedSize: 3000, phoneFileSize: 2000, defaults: defaults)
        XCTAssertFalse(WatchAdRangesSync.watchHoldsServerCopy(id, defaults: defaults))

        // Unknown sizes: the previous behaviour.
        WatchAdRangesSync.noteTransferStarted(episode, defaults: defaults)
        WatchAdRangesSync.noteWatchConfirmed(episodeID: id, reportedSize: nil, phoneFileSize: nil, defaults: defaults)
        XCTAssertTrue(WatchAdRangesSync.watchHoldsServerCopy(id, defaults: defaults))
    }

    func testReplacedFileTransferIsNotQueuedTwice() {
        typealias C = WatchSyncCoordinator
        XCTAssertTrue(C.shouldQueueReplacedFileTransfer(state: "completed", shouldSync: true, onWatch: true, transferInFlight: false))
        XCTAssertFalse(C.shouldQueueReplacedFileTransfer(state: "completed", shouldSync: true, onWatch: true, transferInFlight: true))
        XCTAssertFalse(C.shouldQueueReplacedFileTransfer(state: "queued", shouldSync: true, onWatch: false, transferInFlight: false),
                       "queued rows send the current file after hashing")
        XCTAssertFalse(C.shouldQueueReplacedFileTransfer(state: "transferring", shouldSync: true, onWatch: false, transferInFlight: false))
        XCTAssertFalse(C.shouldQueueReplacedFileTransfer(state: "idle", shouldSync: false, onWatch: false, transferInFlight: false))
    }
}
