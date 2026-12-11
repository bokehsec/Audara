import XCTest
@testable import Audara

/// Routing of the Watch's `updatePlaybackState` message: which item it is about, and when it stops the phone.
final class WatchPlaybackStateRoutingTests: XCTestCase {
    private let episodeID = UUID()
    private let bookID = UUID()
    private let phoneBookID = UUID()

    func testEpisodeMessage_TargetsEpisode_NotPhoneAudiobook() {
        let message: [String: Any] = [
            "action": "updatePlaybackState",
            "episodeId": episodeID.uuidString,
            "contentType": "podcastEpisode",
            "isPlaying": true,
            "currentTime": 120.0
        ]
        let target = WatchConnectivityManager.playbackStateTarget(from: message, currentAudiobookID: phoneBookID)
        XCTAssertEqual(target, .init(contentID: episodeID, isEpisode: true))
    }

    func testEpisodeContentTypeWithoutId_DoesNotFallBackToPhoneAudiobook() {
        let message: [String: Any] = ["contentType": "podcastEpisode", "currentTime": 5.0]
        XCTAssertNil(WatchConnectivityManager.playbackStateTarget(from: message, currentAudiobookID: phoneBookID))
    }

    func testInvalidEpisodeId_DoesNotFallBackToPhoneAudiobook() {
        let message: [String: Any] = ["episodeId": "not-a-uuid", "currentTime": 5.0]
        XCTAssertNil(WatchConnectivityManager.playbackStateTarget(from: message, currentAudiobookID: phoneBookID))
    }

    func testAudiobookMessage_UsesItsOwnId() {
        let message: [String: Any] = ["audiobookId": bookID.uuidString, "currentTime": 5.0]
        let target = WatchConnectivityManager.playbackStateTarget(from: message, currentAudiobookID: phoneBookID)
        XCTAssertEqual(target, .init(contentID: bookID, isEpisode: false))
    }

    func testMessageWithNeitherId_FallsBackToPhoneAudiobook() {
        let message: [String: Any] = ["currentTime": 5.0]
        XCTAssertEqual(
            WatchConnectivityManager.playbackStateTarget(from: message, currentAudiobookID: phoneBookID),
            .init(contentID: phoneBookID, isEpisode: false)
        )
        XCTAssertNil(WatchConnectivityManager.playbackStateTarget(from: message, currentAudiobookID: nil))
    }

    func testPausesPhone_WhenWatchPlaysAndPhonePlaysAnything() {
        XCTAssertTrue(WatchConnectivityManager.shouldPausePhoneForWatchPlayback(
            reportedIsPlaying: true, phoneIsPlaying: true, staleAge: nil))
    }

    func testDoesNotPausePhone_WhenWatchPaused_PhoneIdle_OrReportIsStale() {
        XCTAssertFalse(WatchConnectivityManager.shouldPausePhoneForWatchPlayback(
            reportedIsPlaying: false, phoneIsPlaying: true, staleAge: nil))
        XCTAssertFalse(WatchConnectivityManager.shouldPausePhoneForWatchPlayback(
            reportedIsPlaying: nil, phoneIsPlaying: true, staleAge: nil))
        XCTAssertFalse(WatchConnectivityManager.shouldPausePhoneForWatchPlayback(
            reportedIsPlaying: true, phoneIsPlaying: false, staleAge: nil))
        XCTAssertFalse(WatchConnectivityManager.shouldPausePhoneForWatchPlayback(
            reportedIsPlaying: true, phoneIsPlaying: true, staleAge: 60))
    }

    func testPlayIsSuperseded_WhenWatchStartedItsOwnCopyAfterSendingIt() {
        XCTAssertTrue(WatchConnectivityManager.isPlaySupersededByWatchPlayback(playSentAt: 100, watchPlayingSince: 103))
        XCTAssertTrue(WatchConnectivityManager.isPlaySupersededByWatchPlayback(playSentAt: 100, watchPlayingSince: 100))
    }

    func testPlayIsNotSuperseded_WhenSentAfterWatchPlayback_OrTimesUnknown() {
        XCTAssertFalse(WatchConnectivityManager.isPlaySupersededByWatchPlayback(playSentAt: 110, watchPlayingSince: 103))
        XCTAssertFalse(WatchConnectivityManager.isPlaySupersededByWatchPlayback(playSentAt: nil, watchPlayingSince: 103))
        XCTAssertFalse(WatchConnectivityManager.isPlaySupersededByWatchPlayback(playSentAt: 100, watchPlayingSince: nil))
    }
}
