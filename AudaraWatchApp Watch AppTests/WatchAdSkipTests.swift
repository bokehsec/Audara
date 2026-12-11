import Foundation
import Testing
@testable import AudaraWatchApp_Watch_App

/// PP-3: ad ranges arriving on the Watch, their storage, and the tick-to-seek wiring.
struct WatchAdSkipTests {
    private func makeStore() -> (WatchAdRangeStore, UserDefaults) {
        let defaults = UserDefaults(suiteName: "WatchAdSkipTests-\(UUID().uuidString)")!
        return (WatchAdRangeStore(defaults: defaults), defaults)
    }

    private let ads = [AdRange(start: 60, end: 120), AdRange(start: 900, end: 960)]

    // MARK: Payload decoding

    @Test func updateDecodesEpisodesAndSkipsBadEntries() throws {
        let good = UUID()
        let message: [String: Any] = [
            "action": "adRangesUpdate", "timestamp": 100.0,
            "episodes": [
                ["id": good.uuidString, "r": [60.0, 120.0, 900.0, 960.0]],
                ["id": "not-a-uuid", "r": [1.0, 9.0]],
                ["id": UUID().uuidString, "r": [60.0, 120.0, 900.0]],      // odd count
                ["id": UUID().uuidString],                                 // no ranges
            ]
        ]
        let update = try #require(AdRangeWire.decodeUpdate(message))
        #expect(update.entries == [good: ads])
    }

    @Test func updateWithoutTimestampOrEpisodesIsHarmless() {
        #expect(AdRangeWire.decodeUpdate(["action": "adRangesUpdate"]) == nil)
        #expect(AdRangeWire.decodeUpdate(["timestamp": 5.0, "episodes": "garbage"])?.entries.isEmpty == true)
        #expect(AdRangeWire.decode(["a", "b"]).isEmpty)
    }

    // MARK: Storage

    @Test func transferMetadataIsStoredAndRemovedWithTheEpisode() {
        let (store, _) = makeStore()
        let id = UUID()
        #expect(store.applyTransferMetadata(["adRanges": [60.0, 120.0], "adRangesAt": 100.0], episodeId: id))
        #expect(store.ranges(for: id) == [AdRange(start: 60, end: 120)])
        store.remove(for: id)
        #expect(store.ranges(for: id).isEmpty)
        #expect(store.storedIDs().isEmpty)
    }

    @Test func metadataFromAnOlderPhoneOrWithoutRangesLeavesNothing() {
        let (store, _) = makeStore()
        let id = UUID()
        #expect(!store.applyTransferMetadata(["title": "x"], episodeId: id))
        #expect(!store.applyTransferMetadata(nil, episodeId: id))
        #expect(!store.applyTransferMetadata(["adRangesAt": 100.0], episodeId: id))
        #expect(store.ranges(for: id).isEmpty)
        // Malformed ranges with a stamp: stored as none.
        #expect(!store.applyTransferMetadata(["adRanges": [1.0, 2.0, 3.0], "adRangesAt": 100.0], episodeId: id))
        #expect(store.ranges(for: id).isEmpty)
    }

    @Test func fullMapReplacesOlderAndClearsUnlisted() {
        let (store, _) = makeStore()
        let kept = UUID(), dropped = UUID(), added = UUID()
        store.applyTransferMetadata(["adRanges": [60.0, 120.0], "adRangesAt": 100.0], episodeId: kept)
        store.applyTransferMetadata(["adRanges": [10.0, 50.0], "adRangesAt": 100.0], episodeId: dropped)

        let update = AdRangeWire.Update(timestamp: 200, entries: [kept: ads, added: [AdRange(start: 5, end: 40)]])
        let changed = store.apply(update)
        #expect(changed == [kept, dropped, added])
        #expect(store.ranges(for: kept) == ads)
        #expect(store.ranges(for: dropped).isEmpty)
        #expect(store.ranges(for: added) == [AdRange(start: 5, end: 40)])

        // An empty map withdraws everything.
        _ = store.apply(AdRangeWire.Update(timestamp: 300, entries: [:]))
        #expect(store.storedIDs().isEmpty)
    }

    @Test func staleDeliveriesDoNotOverrideNewerKnowledge() {
        let (store, _) = makeStore()
        let id = UUID()
        // The map (T=200) says this episode has no ranges; a transfer built at T=100 arrives late.
        _ = store.apply(AdRangeWire.Update(timestamp: 200, entries: [:]))
        #expect(!store.applyTransferMetadata(["adRanges": [60.0, 120.0], "adRangesAt": 100.0], episodeId: id))
        #expect(store.ranges(for: id).isEmpty)

        // Metadata newer than the map applies, and an older map does not erase it.
        #expect(store.applyTransferMetadata(["adRanges": [60.0, 120.0], "adRangesAt": 300.0], episodeId: id))
        _ = store.apply(AdRangeWire.Update(timestamp: 250, entries: [:]))
        #expect(store.ranges(for: id) == [AdRange(start: 60, end: 120)])
    }

    // MARK: Wiring: tick -> seek decision

    @Test func entryIntoAnAdSkipsToItsEnd() {
        var controller = AdSkipController()
        controller.configure(ranges: ads, duration: 1800)
        #expect(WatchAdSkipWiring.decide(controller: &controller, time: 30, isPlaying: true, isEpisode: true) == nil)
        let decision = WatchAdSkipWiring.decide(controller: &controller, time: 61, isPlaying: true, isEpisode: true)
        #expect(decision?.range == ads[0])
        #expect(decision?.target == 120)
    }

    @Test func audiobooksNeverSkipAndNeitherDoesAPausedPlayer() {
        #expect(WatchAdSkipWiring.rangesToConfigure(isEpisode: false, stored: ads).isEmpty)
        #expect(WatchAdSkipWiring.rangesToConfigure(isEpisode: true, stored: ads) == ads)

        var controller = AdSkipController()
        controller.configure(ranges: ads, duration: 1800)
        #expect(WatchAdSkipWiring.decide(controller: &controller, time: 70, isPlaying: true, isEpisode: false) == nil)
        #expect(WatchAdSkipWiring.decide(controller: &controller, time: 70, isPlaying: false, isEpisode: true) == nil)
    }

    @Test func listenerSeekIntoAnAdLetsItPlay() {
        var controller = AdSkipController()
        controller.configure(ranges: ads, duration: 1800)
        controller.userSeek(to: 80)
        #expect(WatchAdSkipWiring.decide(controller: &controller, time: 80, isPlaying: true, isEpisode: true) == nil)
        #expect(WatchAdSkipWiring.decide(controller: &controller, time: 95, isPlaying: true, isEpisode: true) == nil)
    }

    @Test func noRangesMeansNoDecisionEver() {
        var controller = AdSkipController()
        #expect(WatchAdSkipWiring.decide(controller: &controller, time: 70, isPlaying: true, isEpisode: true) == nil)
    }

    @Test func resumeInsideAnAdSkipsOnceThePositionArrives() {
        var controller = AdSkipController()
        controller.configure(ranges: ads, duration: 1800)
        controller.expectResume(at: 80)
        // A stale tick from before the seek lands is ignored (even though it is inside no ad here).
        #expect(WatchAdSkipWiring.decide(controller: &controller, time: 0, isPlaying: true, isEpisode: true) == nil)
        #expect(WatchAdSkipWiring.decide(controller: &controller, time: 80.2, isPlaying: true, isEpisode: true)?.target == 120)
    }

    @Test func resumeAtTheStartOfAPreRollIsNotMistakenForAStaleTick() {
        var controller = AdSkipController()
        controller.configure(ranges: [AdRange(start: 0, end: 30)], duration: 1800)
        controller.expectResume(at: 600)
        #expect(WatchAdSkipWiring.decide(controller: &controller, time: 0, isPlaying: true, isEpisode: true) == nil)
    }
}

/// A file replaced on the Watch while its episode is loaded: ranges wait for a fresh player item.
struct WatchReplacedFileGuardTests {
    @Test func loadedEpisodeIsSuppressedUntilTheItemIsRebuilt() {
        var guardState = WatchAdSkipWiring.ReplacedFileGuard()
        let id = UUID()
        let marked = guardState.fileArrived(id: id, loadedEpisodeID: id)
        #expect(marked)
        #expect(guardState.isSuppressed(id))
        guardState.itemCreated()
        #expect(!guardState.isSuppressed(id))
    }

    @Test func otherOrUnloadedEpisodesAreNotAffected() {
        var guardState = WatchAdSkipWiring.ReplacedFileGuard()
        let id = UUID()
        let otherLoaded = guardState.fileArrived(id: id, loadedEpisodeID: UUID())
        let nothingLoaded = guardState.fileArrived(id: id, loadedEpisodeID: nil)
        #expect(!otherLoaded)
        #expect(!nothingLoaded)
        #expect(!guardState.isSuppressed(id))
    }
}
