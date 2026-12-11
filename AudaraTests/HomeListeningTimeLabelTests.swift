import XCTest
@testable import Audara

final class HomeListeningTimeLabelTests: XCTestCase {
    func testRemainingTimeKeepsExistingHourAndMinuteFormatting() {
        XCTAssertEqual(HomeListeningSnapshot.timeLabel(duration: 7_500, currentTime: 600), "1h 55m left")
        XCTAssertEqual(HomeListeningSnapshot.timeLabel(duration: 3_600, currentTime: 1), "59m left")
        XCTAssertEqual(HomeListeningSnapshot.timeLabel(duration: 60, currentTime: 61), "0m left")
        XCTAssertEqual(HomeListeningSnapshot.timeLabel(duration: 120, currentTime: -10), "2m left")
    }

    func testUnknownOrUnsafeTimesRemainUnavailable() {
        for duration in [0, -1, .infinity, .nan, Double(Int.max)] {
            XCTAssertEqual(HomeListeningSnapshot.timeLabel(duration: duration, currentTime: 0), "Duration unavailable")
        }
        for time in [Double.infinity, -.infinity, .nan] {
            XCTAssertEqual(HomeListeningSnapshot.timeLabel(duration: 60, currentTime: time), "Duration unavailable")
        }
    }
}

final class HomeListeningMetadataLabelTests: XCTestCase {
    func testMergesShowAndTimeLeft() {
        XCTAssertEqual(HomeListeningSnapshot.metadataLabel(author: "The Daily", timeLabel: "34m left"), "The Daily · 34m left")
    }

    func testOmitsEmptyAuthor() {
        XCTAssertEqual(HomeListeningSnapshot.metadataLabel(author: "", timeLabel: "34m left"), "34m left")
    }
}
