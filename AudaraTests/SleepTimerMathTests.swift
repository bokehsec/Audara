import XCTest
@testable import Audara

final class SleepTimerMathTests: XCTestCase {

    func testShouldRearm_WhenTimerExpiredForSamePlayable_ReturnsTrue() {
        let playableId = UUID()

        XCTAssertTrue(
            SleepTimerMath.shouldRearm(
                armed: true,
                active: false,
                lastMinutes: 30,
                armedPlayableId: playableId,
                currentPlayableId: playableId
            )
        )
    }

    func testShouldRearm_WhenPlayableChanged_ReturnsFalse() {
        XCTAssertFalse(
            SleepTimerMath.shouldRearm(
                armed: true,
                active: false,
                lastMinutes: 30,
                armedPlayableId: UUID(),
                currentPlayableId: UUID()
            )
        )
    }

    func testRewindTarget_WhenCurrentTimeBelowWindow_ClampsToZero() {
        XCTAssertEqual(
            SleepTimerMath.rewindTarget(currentTime: 3, rewindWindow: 5),
            0,
            accuracy: 0.001
        )
    }

    func testScaledPlayerVolume_WhenUsingRelativeVolume_PreservesMultiplierRatio() {
        let scaled = SleepTimerMath.scaledPlayerVolume(
            originalEffectiveVolume: 0.2,
            originalPlayerVolume: 0.4,
            currentEffectiveVolume: 0.1
        )

        XCTAssertEqual(scaled, 0.2, accuracy: 0.001)
    }
}
