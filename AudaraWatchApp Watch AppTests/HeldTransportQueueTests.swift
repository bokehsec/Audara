import Testing
import Foundation
@testable import AudaraWatchApp_Watch_App

@Suite(.serialized)
struct HeldTransportQueueTests {
    private func msg(_ action: String, ts: Double = 100) -> [String: Any] {
        ["action": action, "timestamp": ts]
    }
    private func actions(_ q: HeldTransportQueue) -> [String] {
        q.entries.map { $0.message["action"] as? String ?? "" }
    }

    @Test
    func newPlayPauseReplacesHeldPlayPause() {
        var q = HeldTransportQueue()
        q.hold(msg("play"), now: 0)
        q.hold(msg("skipForward"), now: 1)
        q.hold(msg("pause"), now: 2)
        q.hold(msg("playPause"), now: 3)
        #expect(actions(q) == ["skipForward", "playPause"])
    }

    @Test
    func oppositePlayStateTapsCancelOut() {
        var q = HeldTransportQueue()
        q.hold(msg("pause"), now: 0)
        q.hold(msg("play"), now: 1)
        #expect(q.isEmpty)
        q.hold(msg("playPause"), now: 2)
        q.hold(msg("skipForward"), now: 3)
        q.hold(msg("playPause"), now: 4)
        #expect(actions(q) == ["skipForward"])
        q.hold(msg("play"), now: 5)
        q.hold(msg("play"), now: 6)
        #expect(actions(q) == ["skipForward", "play"])
    }

    @Test
    func skipsAndSeeksKeepOrderAndCapAtFive() {
        var q = HeldTransportQueue()
        for (i, a) in ["skipForward", "skipBackward", "seek", "skipForward", "skipBackward"].enumerated() {
            q.hold(msg(a, ts: Double(i)), now: Double(i))
        }
        #expect(actions(q) == ["skipForward", "skipBackward", "seek", "skipForward", "skipBackward"])
        q.hold(msg("seek", ts: 9), now: 5)
        #expect(q.entries.count == 5)
        #expect(actions(q) == ["skipBackward", "seek", "skipForward", "skipBackward", "seek"])
        #expect(q.entries.first?.message["timestamp"] as? Double == 1)
    }

    @Test
    func capKeepsPlayStateAndDropsOldestSkip() {
        var q = HeldTransportQueue()
        q.hold(msg("play"), now: 0)
        for _ in 0..<5 { q.hold(msg("skipForward"), now: 1) }
        #expect(q.entries.count == 5)
        #expect(actions(q).first == "play")
    }

    @Test
    func expiredCommandsAreNeverReady() {
        var q = HeldTransportQueue()
        q.hold(msg("skipForward"), now: 0)
        q.hold(msg("skipBackward"), now: 3)
        let result = q.drain(now: 5.0)
        #expect(result.expired.count == 1)
        #expect(result.ready.count == 1)
        #expect(result.ready.first?["action"] as? String == "skipBackward")
        #expect(q.isEmpty)
    }

    @Test
    func justInsideWindowIsReady() {
        var q = HeldTransportQueue()
        q.hold(msg("play"), now: 0)
        #expect(q.removeExpired(now: 4.9).isEmpty)
        #expect(q.drain(now: 4.9).ready.count == 1)
    }

    @Test
    func originalTimestampIsPreserved() {
        var q = HeldTransportQueue()
        q.hold(msg("seek", ts: 1234.5), now: 50)
        let ready = q.drain(now: 52).ready
        #expect(ready.first?["timestamp"] as? Double == 1234.5)
    }
}
