import XCTest
@testable import AudaraWatchApp_Watch_App

/// Queued Watch actions (offline bookmarks, played marks) must all be delivered;
/// only stale live transport commands from older builds are dropped.
final class PendingOpsDeliveryTests: XCTestCase {
    func testBookmarkAndPlayedMarksAreKept() {
        let queue: [[String: Any]] = [
            ["action": "createBookmark", "audiobookId": "A"],
            ["action": "markPlayed", "episodeId": "E"],
            ["action": "markCompleted", "audiobookId": "B"],
            ["action": "updatePosition", "position": 12.0],
        ]
        let out = WatchViewModel.pendingOpsToDeliver(queue)
        XCTAssertEqual(out.compactMap { $0["action"] as? String },
                       ["createBookmark", "markPlayed", "markCompleted", "updatePosition"])
    }

    func testStaleTransportCommandsAreDropped() {
        let queue: [[String: Any]] = [
            ["action": "play"], ["action": "seek", "time": 5.0],
            ["action": "markPlayed", "episodeId": "E"],
            ["action": "skipForward"],
        ]
        let out = WatchViewModel.pendingOpsToDeliver(queue)
        XCTAssertEqual(out.compactMap { $0["action"] as? String }, ["markPlayed"])
    }

    func testOpWithoutActionIsKept() {
        let out = WatchViewModel.pendingOpsToDeliver([["bookmark": "x"]])
        XCTAssertEqual(out.count, 1)
    }
}
