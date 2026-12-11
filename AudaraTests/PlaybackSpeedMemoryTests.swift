import XCTest
import CoreData
@testable import Audara

/// Playback speed is remembered per audiobook and per podcast show, so it
/// survives pause/resume, interruptions, and app relaunches.
@MainActor
final class PlaybackSpeedMemoryTests: XCTestCase {
    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
    }

    override func tearDown() {
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    func testNewAudiobookDefaultsToNormalSpeed() {
        let book = Audiobook(context: context)
        XCTAssertEqual(AudioManager.storedPlaybackRate(for: book), 1.0)
    }

    func testAudiobookUsesItsOwnSpeed() {
        let slow = Audiobook(context: context)
        slow.customSpeed = 1.25
        let fast = Audiobook(context: context)
        fast.customSpeed = 1.75

        XCTAssertEqual(AudioManager.storedPlaybackRate(for: slow), 1.25)
        XCTAssertEqual(AudioManager.storedPlaybackRate(for: fast), 1.75)
    }

    func testEpisodesShareTheirShowSpeed() {
        let show = Podcast(context: context)
        show.customSpeed = 1.5
        let first = Episode(context: context)
        first.podcast = show
        let second = Episode(context: context)
        second.podcast = show

        XCTAssertEqual(AudioManager.storedPlaybackRate(for: first), 1.5)
        XCTAssertEqual(AudioManager.storedPlaybackRate(for: second), 1.5)
    }

    func testOrphanEpisodeAndInvalidValuesFallBackToNormalSpeed() {
        XCTAssertEqual(AudioManager.storedPlaybackRate(for: Episode(context: context)), 1.0)
        XCTAssertEqual(AudioManager.storedPlaybackRate(for: nil), 1.0)

        let book = Audiobook(context: context)
        book.customSpeed = 0
        XCTAssertEqual(AudioManager.storedPlaybackRate(for: book), 1.0)
        book.customSpeed = 9
        XCTAssertEqual(AudioManager.storedPlaybackRate(for: book), 2.0)
    }

    // MARK: - iPhone ↔ Watch sync

    private func isolatedDefaults() -> UserDefaults {
        let suite = "PlaybackSpeedMemoryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeShow(speed: Double = 1.0) -> Podcast {
        let show = Podcast(context: context)
        show.id = UUID()
        show.customSpeed = speed
        return show
    }

    func testWatchSpeedChangeIsAdoptedForTheShow() {
        let defaults = isolatedDefaults()
        let show = makeShow()
        let key = "podcast:\(show.id!.uuidString)"

        let adopted = PlaybackSpeedSync.applyFromWatch(
            [["key": key, "rate": 1.75, "updatedAt": 100.0]], context: context, defaults: defaults
        )

        XCTAssertEqual(adopted, [key])
        XCTAssertEqual(show.customSpeed, 1.75)
    }

    func testOlderWatchSpeedDoesNotOverrideNewerPhoneChange() {
        let defaults = isolatedDefaults()
        let show = makeShow(speed: 1.5)
        let key = "podcast:\(show.id!.uuidString)"
        defaults.set([key: 200.0], forKey: PlaybackSpeedSync.timestampsDefaultsKey)

        let adopted = PlaybackSpeedSync.applyFromWatch(
            [["key": key, "rate": 1.0, "updatedAt": 150.0]], context: context, defaults: defaults
        )

        XCTAssertTrue(adopted.isEmpty)
        XCTAssertEqual(show.customSpeed, 1.5)
    }

    func testWatchSpeedForUnknownItemIsIgnored() {
        let adopted = PlaybackSpeedSync.applyFromWatch(
            [["key": "audiobook:\(UUID().uuidString)", "rate": 1.5, "updatedAt": 100.0]],
            context: context, defaults: isolatedDefaults()
        )
        XCTAssertTrue(adopted.isEmpty)
    }

    func testSpeedMapSentToWatchSkipsUntouchedItems() {
        let defaults = isolatedDefaults()
        let fast = makeShow(speed: 1.5)
        _ = makeShow()
        let resetToNormal = makeShow()
        let resetKey = "podcast:\(resetToNormal.id!.uuidString)"
        defaults.set([resetKey: 50.0], forKey: PlaybackSpeedSync.timestampsDefaultsKey)

        let entries = PlaybackSpeedSync.allEntries(context: context, defaults: defaults)
        let byKey = Dictionary(uniqueKeysWithValues: entries.map { ($0["key"] as! String, $0) })

        XCTAssertEqual(byKey.count, 2)
        XCTAssertEqual(byKey["podcast:\(fast.id!.uuidString)"]?["rate"] as? Double, 1.5)
        XCTAssertEqual(byKey[resetKey]?["updatedAt"] as? Double, 50.0)
    }

    func testBackupWithoutAudiobookSpeedStillDecodes() throws {
        let json = """
        {"id":"\(UUID().uuidString)","title":"Old Backup","filename":"a.m4b","duration":10,
         "currentTime":0,"isCompleted":false,"dateAdded":0,"shouldSyncToWatch":false,
         "chapters":[],"bookmarks":[],"sourceParts":[]}
        """
        let decoded = try JSONDecoder().decode(ExportedAudiobook.self, from: Data(json.utf8))
        XCTAssertNil(decoded.customSpeed)
    }
}
