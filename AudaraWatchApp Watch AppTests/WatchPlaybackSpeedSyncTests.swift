import Testing
import Foundation
@testable import AudaraWatchApp_Watch_App

/// The Watch merges the iPhone's per-book/per-show speeds: newest change wins.
@Suite(.serialized)
@MainActor
struct WatchPlaybackSpeedSyncTests {
    private let defaultsKey = "watch_playback_speeds_v2"

    private func withIsolatedSpeeds(_ body: () -> Void) {
        let saved = UserDefaults.standard.object(forKey: defaultsKey)
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        defer { UserDefaults.standard.set(saved, forKey: defaultsKey) }
        body()
    }

    private func rate(in entries: [[String: Any]], for key: String) -> Double? {
        entries.first { $0["key"] as? String == key }?["rate"] as? Double
    }

    @Test
    func adoptsNewerPhoneSpeedAndKeepsNewerWatchSpeed() {
        withIsolatedSpeeds {
            let manager = WatchAudioManager()
            manager.mergePlaybackSpeeds([
                ["key": "podcast:A", "rate": 1.5, "updatedAt": 100.0],
                ["key": "audiobook:B", "rate": 1.25, "updatedAt": 300.0]
            ])
            manager.mergePlaybackSpeeds([
                ["key": "podcast:A", "rate": 1.75, "updatedAt": 200.0],
                ["key": "audiobook:B", "rate": 2.0, "updatedAt": 250.0]
            ])

            let entries = manager.playbackSpeedEntries()
            #expect(rate(in: entries, for: "podcast:A") == 1.75)
            #expect(rate(in: entries, for: "audiobook:B") == 1.25)
        }
    }

    @Test
    func ignoresMalformedEntries() {
        withIsolatedSpeeds {
            let manager = WatchAudioManager()
            manager.mergePlaybackSpeeds([
                ["key": "podcast:A", "rate": 0.0, "updatedAt": 1.0],
                ["key": "podcast:B", "updatedAt": 1.0],
                ["rate": 1.5, "updatedAt": 1.0]
            ])
            #expect(manager.playbackSpeedEntries().isEmpty)
        }
    }
}
