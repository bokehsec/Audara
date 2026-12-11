import XCTest
@testable import Audara

final class AdSkipControllerTests: XCTestCase {

    // MARK: Normalisation

    private func segment(_ start: Double, _ end: Double, kind: String = "ad", status: String? = "active") -> PinePodsSkipSegment {
        var json: [String: Any] = ["segment_id": 1, "kind": kind, "start_time": start, "end_time": end]
        if let status { json["status"] = status }
        return try! JSONDecoder().decode(PinePodsSkipSegment.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testNormalizerKeepsOnlyActiveAndConfirmedAds() {
        let ranges = AdSegmentNormalizer.ranges(from: [
            segment(10, 40), segment(100, 130, status: "confirmed"),
            segment(200, 230, status: "dismissed"), segment(300, 330, kind: "silence"),
            segment(400, 430, status: nil)
        ])
        XCTAssertEqual(ranges, [AdRange(start: 10, end: 40), AdRange(start: 100, end: 130)])
    }

    func testNormalizerSortsClampsMergesAndDropsShortRanges() {
        let ranges = AdSegmentNormalizer.ranges(from: [
            segment(500, 560), segment(-5, 20), segment(15, 40), segment(40, 50),
            segment(300, 302.5), segment(700, 700)
        ])
        XCTAssertEqual(ranges, [AdRange(start: 0, end: 50), AdRange(start: 500, end: 560)])
    }

    func testStoredMarksNeedAnalysisOrSegments() throws {
        let none = try JSONDecoder().decode(PinePodsSkipSegments.self, from: Data(#"{"ad_audio":null,"segments":[]}"#.utf8))
        XCTAssertNil(PinePodsAdSkipCoordinator.storedMarks(from: none))
        let analysedNoAds = try JSONDecoder().decode(PinePodsSkipSegments.self, from:
            Data(#"{"ad_audio":{"analyzed":{"duration":1666.4},"download":"match"},"segments":[]}"#.utf8))
        XCTAssertEqual(PinePodsAdSkipCoordinator.storedMarks(from: analysedNoAds),
                       .init(ranges: [], analyzedDuration: 1666.4, downloadState: "match"))
    }

    // MARK: Fit rule

    func testFitRuleServerCopyNeedsMatch() {
        XCTAssertTrue(AdMarksFitRule.isUsable(localFileIsServerCopy: true, downloadState: "match", analyzedDuration: 1666, assetDuration: nil))
        XCTAssertFalse(AdMarksFitRule.isUsable(localFileIsServerCopy: true, downloadState: "mismatch", analyzedDuration: 1666, assetDuration: 1539))
        XCTAssertFalse(AdMarksFitRule.isUsable(localFileIsServerCopy: true, downloadState: nil, analyzedDuration: 1666, assetDuration: nil))
    }

    func testFitRuleByDuration() {
        // 0.3 % of 1666 = 5.0 s
        XCTAssertTrue(AdMarksFitRule.isUsable(localFileIsServerCopy: false, downloadState: nil, analyzedDuration: 1666, assetDuration: 1670))
        XCTAssertFalse(AdMarksFitRule.isUsable(localFileIsServerCopy: false, downloadState: nil, analyzedDuration: 1666, assetDuration: 1672))
        XCTAssertFalse(AdMarksFitRule.isUsable(localFileIsServerCopy: false, downloadState: nil, analyzedDuration: 1666, assetDuration: 1539))
        // Short episodes get at least 2 s.
        XCTAssertTrue(AdMarksFitRule.isUsable(localFileIsServerCopy: false, downloadState: nil, analyzedDuration: 300, assetDuration: 301.9))
        XCTAssertFalse(AdMarksFitRule.isUsable(localFileIsServerCopy: false, downloadState: nil, analyzedDuration: 300, assetDuration: 302.5))
        XCTAssertFalse(AdMarksFitRule.isUsable(localFileIsServerCopy: false, downloadState: nil, analyzedDuration: 0, assetDuration: 300))
        XCTAssertFalse(AdMarksFitRule.isUsable(localFileIsServerCopy: false, downloadState: "match", analyzedDuration: 1666, assetDuration: 1539))
    }

    // MARK: Controller

    private func controller(_ ranges: [AdRange], duration: Double = 1000) -> AdSkipController {
        var controller = AdSkipController()
        controller.configure(ranges: ranges, duration: duration)
        return controller
    }

    private let ad = AdRange(start: 100, end: 160)

    func testNaturalEntrySkipsToRangeEnd() {
        var c = controller([ad])
        XCTAssertNil(c.tick(time: 99.8))
        XCTAssertEqual(c.tick(time: 100.1), .skip(range: ad, to: 160))
    }

    func testStaleTicksAfterSkipDoNotSkipAgain() {
        var c = controller([ad])
        XCTAssertNotNil(c.tick(time: 100.2))
        XCTAssertNil(c.tick(time: 100.4))   // the seek has not landed yet
        XCTAssertNil(c.tick(time: 100.6))
        XCTAssertNil(c.tick(time: 160.1))   // landed
        XCTAssertNil(c.tick(time: 160.3))
    }

    func testUserSeekIntoRangeIsNotSkippedUntilItLeaves() {
        var c = controller([ad])
        c.userSeek(to: 120)
        XCTAssertNil(c.tick(time: 120.2))
        XCTAssertNil(c.tick(time: 140))
        XCTAssertNil(c.tick(time: 159.5))
        XCTAssertNil(c.tick(time: 161))     // left: armed again
        // Seeking back into it by playback of the next lap would skip; here a fresh seek-back counts as the listener's.
        c.userSeek(to: 110)
        XCTAssertNil(c.tick(time: 110.2))
    }

    func testRangeIsArmedAgainAfterListenerLeavesIt() {
        var c = controller([ad])
        c.userSeek(to: 120)
        XCTAssertNil(c.tick(time: 120.2))
        XCTAssertNil(c.tick(time: 170))
        c.userSeek(to: 90)                  // back before the ad
        XCTAssertNil(c.tick(time: 90.2))
        XCTAssertEqual(c.tick(time: 100.5), .skip(range: ad, to: 160))
    }

    func testUserSeekBeforeRangeThenPlayingIntoItSkips() {
        var c = controller([ad])
        c.userSeek(to: 50)
        XCTAssertNil(c.tick(time: 50.2))
        XCTAssertEqual(c.tick(time: 100.2), .skip(range: ad, to: 160))
    }

    func testStaleTickBeforeUserSeekLandsDoesNotOverrideIt() {
        var c = controller([ad])
        // Playing inside the ad's skip zone, the listener scrubs far away just before a tick.
        c.userSeek(to: 500)
        XCTAssertNil(c.tick(time: 101))     // old position, seek not landed
        XCTAssertNil(c.tick(time: 500.1))
    }

    func testUndoSeekToStartPlaysTheAd() {
        var c = controller([ad])
        XCTAssertEqual(c.tick(time: 100.3), .skip(range: ad, to: 160))
        XCTAssertNil(c.tick(time: 160.2))
        c.userSeek(to: ad.start)            // Undo seeks through the normal path
        XCTAssertNil(c.tick(time: 100.1))
        XCTAssertNil(c.tick(time: 130))
        XCTAssertNil(c.tick(time: 161))     // finished listening; ad is behind
    }

    func testPreRollAtZeroSkipsWithoutUserSeek() {
        var c = controller([AdRange(start: 0, end: 45)])
        XCTAssertEqual(c.tick(time: 0.05), .skip(range: AdRange(start: 0, end: 45), to: 45))
    }

    func testResumeInsideRangeSkips() {
        var c = controller([ad])
        XCTAssertEqual(c.tick(time: 130), .skip(range: ad, to: 160))
    }

    func testPostRollIsLeftToFinishNormally() {
        var c = controller([AdRange(start: 960, end: 1000)], duration: 1000)
        XCTAssertNil(c.tick(time: 970))
        var near = controller([AdRange(start: 960, end: 999.5)], duration: 1000)
        XCTAssertNil(near.tick(time: 970))
    }

    func testTargetIsClampedBelowEndOfEpisode() {
        var c = controller([AdRange(start: 900, end: 998.4)], duration: 1000)
        XCTAssertEqual(c.tick(time: 905), .skip(range: AdRange(start: 900, end: 998.4), to: 998.4))
        var d = controller([AdRange(start: 900, end: 999.2)], duration: 1000)
        // Within the last second of the file: treated as a post-roll.
        XCTAssertNil(d.tick(time: 905))
    }

    func testAdjacentRangesAreSkippedOneAfterTheOther() {
        let first = AdRange(start: 100, end: 130), second = AdRange(start: 131, end: 170)
        var c = controller([first, second])
        XCTAssertEqual(c.tick(time: 100.2), .skip(range: first, to: 130))
        XCTAssertNil(c.tick(time: 130.1))
        XCTAssertEqual(c.tick(time: 131.2), .skip(range: second, to: 170))
    }

    func testOverlappingRangesMerge() {
        var c = controller([AdRange(start: 100, end: 140), AdRange(start: 130, end: 170)])
        XCTAssertEqual(c.ranges, [AdRange(start: 100, end: 170)])
        XCTAssertEqual(c.tick(time: 101), .skip(range: AdRange(start: 100, end: 170), to: 170))
    }

    func testNoRangesDoesNothing() {
        var c = controller([])
        XCTAssertFalse(c.hasRanges)
        XCTAssertNil(c.tick(time: 50))
        c.userSeek(to: 10)
        XCTAssertNil(c.tick(time: 10.1))
    }

    func testLastSecondOfRangeIsNotSkipped() {
        var c = controller([ad])
        XCTAssertNil(c.tick(time: 159.2))
    }

    func testResetClearsEverything() {
        var c = controller([ad])
        c.reset()
        XCTAssertFalse(c.hasRanges)
        XCTAssertNil(c.tick(time: 120))
    }

    func testReconfiguringWithSameRangesKeepsListenerChoice() {
        var c = controller([ad])
        c.userSeek(to: 120)
        c.configure(ranges: [ad], duration: 1000)
        XCTAssertNil(c.tick(time: 125))
    }
}
