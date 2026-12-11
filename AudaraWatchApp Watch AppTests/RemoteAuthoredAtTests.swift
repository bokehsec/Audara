import XCTest
@testable import AudaraWatchApp_Watch_App

/// Phone positions are stamped with when the phone sent them, not when they arrived.
final class RemoteAuthoredAtTests: XCTestCase {
    func testUsesSentAt() {
        XCTAssertEqual(WatchViewModel.remoteAuthoredAt(["sentAt": 1_000.0]), 1_000)
    }

    func testFallsBackToTimestamp() {
        XCTAssertEqual(WatchViewModel.remoteAuthoredAt(["timestamp": 2_000.0]), 2_000)
    }

    func testSnapshotStampWinsOverOuterMessage() {
        XCTAssertEqual(WatchViewModel.remoteAuthoredAt(["sentAt": 1_000.0], ["sentAt": 5_000.0]), 1_000)
    }

    func testOuterMessageUsedWhenSnapshotUnstamped() {
        XCTAssertEqual(WatchViewModel.remoteAuthoredAt(["currentTime": 5.0], ["sentAt": 5_000.0]), 5_000)
    }

    func testUnstampedIsNil() {
        XCTAssertNil(WatchViewModel.remoteAuthoredAt(["currentTime": 5.0]))
        XCTAssertNil(WatchViewModel.remoteAuthoredAt(["sentAt": 0.0]))
    }
}
