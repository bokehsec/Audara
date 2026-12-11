import XCTest
@testable import Audara

/// The pure three-way merge and push mapping.
final class PinePodsMergeTests: XCTestCase {
    private typealias S = PinePodsPlayState
    private let early = Date(timeIntervalSince1970: 1_000)
    private let late = Date(timeIntervalSince1970: 2_000)

    private func decide(
        base: S?, local: S, remote: S,
        localAt: Date? = nil, remoteAt: Date? = nil, playback: PinePodsPlaybackContext = .idle
    ) -> PinePodsMergeDecision {
        PinePodsMerger.decide(base: base, local: local, remote: remote, localChangedAt: localAt, remoteChangedAt: remoteAt, playback: playback)
    }

    // MARK: State equality

    func testPositionToleranceIsTwoSeconds() {
        XCTAssertTrue(S(played: false, position: 100).matches(S(played: false, position: 102)))
        XCTAssertFalse(S(played: false, position: 100).matches(S(played: false, position: 102.5)))
        XCTAssertTrue(S(played: true, position: 0).matches(S(played: true, position: 900)))
        XCTAssertFalse(S(played: true, position: 0).matches(S(played: false, position: 0)))
    }

    func testRemoteStateMapping() {
        func record(done: Bool, listen: Double?) -> PinePodsEpisodeRecord {
            PinePodsEpisodeRecord(episodeID: 1, completed: done)
                .with(listen: listen)
        }
        XCTAssertEqual(S.remote(record(done: true, listen: 1800)), S(played: true, position: 0))
        XCTAssertEqual(S.remote(record(done: false, listen: 321)), S(played: false, position: 321))
        XCTAssertEqual(S.remote(record(done: false, listen: nil)), S(played: false, position: 0))
    }

    // MARK: First sync

    func testFirstSyncPlayedWinsEitherWay() {
        XCTAssertEqual(decide(base: nil, local: S(played: false, position: 500), remote: S(played: true, position: 0)), .applyRemote)
        XCTAssertEqual(decide(base: nil, local: S(played: true, position: 0), remote: S(played: false, position: 500)), .pushLocal)
    }

    func testFirstSyncLargerPositionWins() {
        XCTAssertEqual(decide(base: nil, local: S(played: false, position: 100), remote: S(played: false, position: 400)), .applyRemote)
        XCTAssertEqual(decide(base: nil, local: S(played: false, position: 400), remote: S(played: false, position: 100)), .pushLocal)
    }

    func testFirstSyncAgreementIsInSync() {
        XCTAssertEqual(decide(base: nil, local: S(played: false, position: 100), remote: S(played: false, position: 101)), .inSync)
        XCTAssertEqual(decide(base: nil, local: S(played: true, position: 0), remote: S(played: true, position: 0)), .inSync)
    }

    // MARK: Three-way

    func testOnlyRemoteChangedAppliesRemote() {
        let base = S(played: false, position: 100)
        XCTAssertEqual(decide(base: base, local: S(played: false, position: 101), remote: S(played: false, position: 900)), .applyRemote)
        XCTAssertEqual(decide(base: base, local: base, remote: S(played: true, position: 0)), .applyRemote)
    }

    func testOnlyLocalChangedPushes() {
        let base = S(played: false, position: 100)
        XCTAssertEqual(decide(base: base, local: S(played: false, position: 900), remote: S(played: false, position: 100)), .pushLocal)
        XCTAssertEqual(decide(base: base, local: S(played: true, position: 0), remote: base), .pushLocal)
    }

    func testNeitherChangedIsInSync() {
        let base = S(played: false, position: 100)
        XCTAssertEqual(decide(base: base, local: S(played: false, position: 101), remote: S(played: false, position: 99)), .inSync)
    }

    func testBothChangedNewerWins() {
        let base = S(played: false, position: 100)
        let local = S(played: false, position: 300)
        let remote = S(played: false, position: 700)
        XCTAssertEqual(decide(base: base, local: local, remote: remote, localAt: early, remoteAt: late), .applyRemote)
        XCTAssertEqual(decide(base: base, local: local, remote: remote, localAt: late, remoteAt: early), .pushLocal)
    }

    func testBothChangedWithoutServerDateLocalWins() {
        let base = S(played: false, position: 100)
        XCTAssertEqual(decide(base: base, local: S(played: false, position: 300), remote: S(played: false, position: 700), localAt: early, remoteAt: nil), .pushLocal)
    }

    func testBothChangedWithoutLocalDateServerDateWins() {
        let base = S(played: false, position: 100)
        XCTAssertEqual(decide(base: base, local: S(played: false, position: 300), remote: S(played: false, position: 700), localAt: nil, remoteAt: late), .applyRemote)
    }

    func testPlayedVersusPositionConflict() {
        let base = S(played: false, position: 100)
        // Played on the server at 2000, listened a bit more locally at 1000: played wins by date.
        XCTAssertEqual(decide(base: base, local: S(played: false, position: 400), remote: S(played: true, position: 0), localAt: early, remoteAt: late), .applyRemote)
        // Marked unplayed locally later than the server's played state: local wins.
        let playedBase = S(played: true, position: 0)
        XCTAssertEqual(decide(base: playedBase, local: S(played: false, position: 0), remote: S(played: false, position: 640), localAt: late, remoteAt: early), .pushLocal)
    }

    // MARK: Currently playing guard

    func testNeverAppliesRemoteToThePlayingEpisode() {
        let base = S(played: false, position: 100)
        // Local also changed: push local instead.
        XCTAssertEqual(decide(base: base, local: S(played: false, position: 300), remote: S(played: false, position: 700),
                              localAt: early, remoteAt: late, playback: .playing), .pushLocal)
        // First sync while playing: the listener's spot is the truth.
        XCTAssertEqual(decide(base: nil, local: S(played: false, position: 50), remote: S(played: false, position: 700), playback: .playing), .pushLocal)
        // Local unchanged: leave it for later rather than overwrite the server with a stale spot.
        XCTAssertEqual(decide(base: base, local: S(played: false, position: 101), remote: S(played: false, position: 700), playback: .playing), .deferred)
    }

    func testLoadedButPausedAcceptsPositionsButNotPlayedState() {
        let base = S(played: false, position: 100)
        XCTAssertEqual(decide(base: base, local: base, remote: S(played: false, position: 700), playback: .loaded), .applyRemote)
        XCTAssertEqual(decide(base: base, local: base, remote: S(played: true, position: 0), playback: .loaded), .deferred)
        // Played here, then un-played and resumed elsewhere: safe to take while paused.
        let played = S(played: true, position: 0)
        XCTAssertEqual(decide(base: played, local: played, remote: S(played: false, position: 60), playback: .loaded), .applyRemote)
    }

    // MARK: Push mapping

    func testPushPlanPlayed() {
        XCTAssertEqual(PinePodsPushPlan.operations(local: S(played: true, position: 0), remotePlayed: false), [.markCompleted])
        XCTAssertEqual(PinePodsPushPlan.operations(local: S(played: true, position: 0), remotePlayed: true), [.markCompleted])
    }

    func testPushPlanUnplayedWithPosition() {
        XCTAssertEqual(PinePodsPushPlan.operations(local: S(played: false, position: 120), remotePlayed: true),
                       [.markUncompleted, .recordListen(seconds: 120)])
    }

    func testPushPlanUnplayedAtZeroOnlyUncompletes() {
        XCTAssertEqual(PinePodsPushPlan.operations(local: S(played: false, position: 0), remotePlayed: true), [.markUncompleted])
    }

    func testPushPlanPlainPosition() {
        XCTAssertEqual(PinePodsPushPlan.operations(local: S(played: false, position: 300), remotePlayed: false), [.recordListen(seconds: 300)])
        // Rewinding to the start still tells the server.
        XCTAssertEqual(PinePodsPushPlan.operations(local: S(played: false, position: 0), remotePlayed: false), [.recordListen(seconds: 0)])
    }
}

extension PinePodsEpisodeRecord {
    init(episodeID: Int64, completed: Bool) {
        self.init(episodeID: episodeID, title: nil, pubDate: nil, audioURL: nil, duration: nil, listenDuration: nil,
                  completed: completed, podcastName: nil, listenDate: nil, podcastID: nil, feedURL: nil)
    }

    func with(listen: Double?) -> PinePodsEpisodeRecord {
        var copy = self
        copy.listenDuration = listen
        return copy
    }
}
