import Foundation
import Testing
@testable import AudaraWatchApp_Watch_App

struct WatchLocalDownloadInventoryTests {
    @Test func episodesRequireExactIdentitySupportedExtensionAndBytes() {
        let id = UUID()
        var inventory = WatchLocalDownloadInventory()
        inventory.files = ["episode_\(id).mp3": 10]
        #expect(inventory.hasPlayableEpisode(id: id))
        for name in ["episode_\(id).mp3.partial", "episode_\(id)_extra.mp3", "episode_\(id).json"] {
            inventory.files = [name: 10]
            #expect(!inventory.hasPlayableEpisode(id: id))
        }
        inventory.files = ["episode_\(id).m4a": 0]
        #expect(!inventory.hasPlayableEpisode(id: id))
    }

    @Test func audiobookSegmentsPreserveIdentityAndLegacyFallback() {
        let id = UUID()
        let segmentID = UUID()
        let segment = WatchAudioSegment(from: [
            "id": segmentID.uuidString, "segmentIndex": 0, "fileSize": 12
        ])
        let name = "\(id)_segment_0.m4a"
        var inventory = WatchLocalDownloadInventory()
        inventory.files = [name: 12]
        #expect(inventory.hasPlayableAudiobook(id: id, segments: [segment]))
        inventory.identities = [name: ["segmentId": UUID().uuidString]]
        #expect(!inventory.hasPlayableAudiobook(id: id, segments: [segment]))
        inventory.identities = [name: ["segmentId": segmentID.uuidString]]
        #expect(inventory.hasPlayableAudiobook(id: id, segments: [segment]))
        inventory.files[name] = 11
        #expect(!inventory.hasPlayableAudiobook(id: id, segments: [segment]))
        #expect(inventory.hasPlayableAudiobook(id: id, segments: []))
        inventory.files = ["\(id)_segment_invalid.m4a": 12]
        #expect(!inventory.hasPlayableAudiobook(id: id, segments: []))
        inventory.files = ["\(id).m4a": 12]
        #expect(inventory.hasPlayableAudiobook(id: id, segments: [segment]))
    }
}
