import XCTest
import CoreData
@testable import Audara

/// The 5-second position save must survive a concurrent change to the same episode
/// (feed refresh, Watch sync, download update). Device logs showed "Could not merge
/// changes" failures when it used a context with no merge policy.
final class PlaybackPositionSaveConflictTests: XCTestCase {
    func testPositionSaveSucceedsAfterConcurrentChange() throws {
        // A real SQLite store: the in-memory store doesn't do optimistic locking,
        // so it can't reproduce the device's "Could not merge changes".
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let persistence = PersistenceController(storeURL: dir.appendingPathComponent("Test.sqlite"))
        let view = persistence.viewContext

        let podcast = Podcast(context: view)
        podcast.id = UUID()
        podcast.feedURL = "https://example.com/feed.xml"
        podcast.title = "Show"
        podcast.subscribed = Date()
        podcast.refreshInterval = 21600
        podcast.autoDownload = false
        podcast.syncToWatch = false
        podcast.customSpeed = 1
        podcast.includeInOnDeck = true
        podcast.notificationsEnabled = true
        podcast.retentionPolicy = "all"
        let episode = Episode(context: view)
        episode.id = UUID()
        episode.guid = "g"
        episode.title = "Old title"
        episode.pubDate = Date()
        episode.duration = 3600
        episode.enclosureURL = "https://example.com/e.mp3"
        episode.dateAdded = Date()
        episode.isNew = true
        episode.podcast = podcast
        try view.save()
        let objectID = episode.objectID

        // The position save stages its change...
        let saveContext = persistence.makeBackgroundContext(name: "playbackPositionSave")
        saveContext.performAndWait {
            let bg = try! saveContext.existingObject(with: objectID) as! Episode
            PlaybackReplayPolicy.applyPlaybackPosition(667, to: bg, whilePlaying: true)
        }
        // ...another context saves the same episode in between (feed refresh, Watch sync)...
        episode.title = "New title"
        try view.save()

        // ...and then the position save commits.
        var saveError: Error?
        saveContext.performAndWait {
            do { try saveContext.save() } catch { saveError = error }
        }
        XCTAssertNil(saveError)

        view.refreshAllObjects()
        XCTAssertEqual(episode.currentTime, 667, accuracy: 0.001)
        XCTAssertEqual(episode.title, "New title")
    }
}
