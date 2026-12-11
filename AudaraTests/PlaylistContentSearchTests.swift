import XCTest
import CoreData
@testable import Audara

@MainActor
final class PlaylistContentSearchTests: XCTestCase {
    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!
    private var service: PodcastService!

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
        service = PodcastService(persistenceController: persistenceController)
    }

    override func tearDown() {
        service = nil
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    func testShowTitleMatchReturnsShow() throws {
        let show = makePodcast(title: "Daily Signals")
        try context.save()

        let results = try service.searchPlaylistContent(matching: "signals")

        XCTAssertEqual(results.podcasts.map(\.objectID), [show.objectID])
    }

    func testAuthorMatchReturnsShow() throws {
        let show = makePodcast(title: "Morning Dispatch", author: "Radio Lab North")
        try context.save()

        let results = try service.searchPlaylistContent(matching: "radio lab")

        XCTAssertEqual(results.podcasts.map(\.objectID), [show.objectID])
    }

    func testEpisodeTitleMatchReturnsEpisode() throws {
        let show = makePodcast(title: "Tech Feed")
        let episode = makeEpisode(podcast: show, title: "The Swift Update")
        try context.save()

        let results = try service.searchPlaylistContent(matching: "swift")

        XCTAssertEqual(results.episodes.map(\.objectID), [episode.objectID])
    }

    func testPodcastTitleQueryReturnsShowEpisodes() throws {
        let show = makePodcast(title: "Field Notes")
        let newer = makeEpisode(podcast: show, title: "Water", pubDate: Date(timeIntervalSince1970: 200))
        let older = makeEpisode(podcast: show, title: "Trail", pubDate: Date(timeIntervalSince1970: 100))
        try context.save()

        let results = try service.searchPlaylistContent(matching: "field")

        XCTAssertEqual(results.podcasts.map(\.objectID), [show.objectID])
        XCTAssertEqual(results.episodes.map(\.objectID), [newer.objectID, older.objectID])
    }

    func testSearchExcludesDeletedPodcastsAndEpisodes() throws {
        let deletedShow = makePodcast(title: "Deleted Show")
        _ = makeEpisode(podcast: deletedShow, title: "Deleted Episode")
        context.delete(deletedShow)
        try context.save()

        let results = try service.searchPlaylistContent(matching: "deleted")

        XCTAssertTrue(results.podcasts.isEmpty)
        XCTAssertTrue(results.episodes.isEmpty)
    }

    private func makePodcast(title: String, author: String? = nil) -> Podcast {
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.feedURL = "https://example.com/\(UUID().uuidString).xml"
        podcast.title = title
        podcast.author = author
        podcast.subscribed = Date()
        podcast.refreshInterval = 21600
        podcast.autoDownload = false
        podcast.syncToWatch = false
        podcast.customSpeed = 1
        podcast.includeInOnDeck = true
        podcast.notificationsEnabled = true
        podcast.retentionPolicy = "all"
        return podcast
    }

    private func makeEpisode(
        podcast: Podcast,
        title: String,
        pubDate: Date = Date()
    ) -> Episode {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.guid = UUID().uuidString
        episode.title = title
        episode.pubDate = pubDate
        episode.duration = 120
        episode.enclosureURL = "https://example.com/\(UUID().uuidString).mp3"
        episode.dateAdded = Date()
        episode.isNew = true
        episode.podcast = podcast
        return episode
    }
}
