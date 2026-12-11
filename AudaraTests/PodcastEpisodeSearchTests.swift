import XCTest
import CoreData
@testable import Audara

/// Covers searching a single podcast's episodes from the detail screen.
///
/// The detail list is paginated (`PodcastViewModel.pageSize` at a time), so
/// search must query the database rather than filter the loaded pages —
/// otherwise matches in a long show's back catalog are invisible until the
/// user has scrolled far enough to load them.
@MainActor
final class PodcastEpisodeSearchTests: XCTestCase {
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

    /// The regression this feature fixes: a match far beyond the first page
    /// must still be found without the user scrolling to it.
    func testFindsMatchBeyondFirstPage() throws {
        let show = makePodcast(title: "Long Runner")
        // 200 episodes, newest first by pubDate. The match sits at index 180,
        // several pages past what the detail list holds on open.
        for index in 0..<200 {
            let title = index == 180 ? "The Buried Interview" : "Episode \(index)"
            _ = makeEpisode(
                podcast: show,
                title: title,
                pubDate: Date(timeIntervalSince1970: Double(10_000 - index))
            )
        }
        try context.save()

        let firstPage = service.getEpisodes(for: show, limit: PodcastViewModel.pageSize, offset: 0)
        XCTAssertEqual(firstPage.count, PodcastViewModel.pageSize)
        XCTAssertFalse(
            firstPage.contains { $0.title == "The Buried Interview" },
            "Precondition: the match must not be in the first loaded page"
        )

        let results = service.searchEpisodes(for: show, matching: "buried")

        XCTAssertEqual(results.map(\.title), ["The Buried Interview"])
    }

    /// Search must not be capped at a page's worth of results.
    func testReturnsAllMatchesNotJustOnePage() throws {
        let show = makePodcast(title: "Interview Show")
        for index in 0..<120 {
            _ = makeEpisode(
                podcast: show,
                title: "Interview \(index)",
                pubDate: Date(timeIntervalSince1970: Double(10_000 - index))
            )
        }
        try context.save()

        let results = service.searchEpisodes(for: show, matching: "interview")

        XCTAssertEqual(results.count, 120)
    }

    func testMatchesEpisodeDescription() throws {
        let show = makePodcast(title: "Notes")
        let episode = makeEpisode(podcast: show, title: "Untitled")
        episode.desc = "A conversation about migratory birds"
        try context.save()

        let results = service.searchEpisodes(for: show, matching: "migratory")

        XCTAssertEqual(results.map(\.objectID), [episode.objectID])
    }

    func testSearchIsScopedToTheGivenPodcast() throws {
        let show = makePodcast(title: "Show A")
        let other = makePodcast(title: "Show B")
        let mine = makeEpisode(podcast: show, title: "Shared Topic")
        _ = makeEpisode(podcast: other, title: "Shared Topic")
        try context.save()

        let results = service.searchEpisodes(for: show, matching: "shared topic")

        XCTAssertEqual(results.map(\.objectID), [mine.objectID])
    }

    func testSearchIsCaseAndDiacriticInsensitive() throws {
        let show = makePodcast(title: "Cafe Show")
        let episode = makeEpisode(podcast: show, title: "Café Culture")
        try context.save()

        XCTAssertEqual(
            service.searchEpisodes(for: show, matching: "CAFE").map(\.objectID),
            [episode.objectID]
        )
    }

    func testEmptyQueryReturnsNothing() throws {
        let show = makePodcast(title: "Show")
        _ = makeEpisode(podcast: show, title: "Anything")
        try context.save()

        XCTAssertTrue(service.searchEpisodes(for: show, matching: "   ").isEmpty)
    }

    func testLimitIsHonouredWhenSupplied() throws {
        let show = makePodcast(title: "Show")
        for index in 0..<10 {
            _ = makeEpisode(
                podcast: show,
                title: "Match \(index)",
                pubDate: Date(timeIntervalSince1970: Double(10_000 - index))
            )
        }
        try context.save()

        XCTAssertEqual(service.searchEpisodes(for: show, matching: "match", limit: 3).count, 3)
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

    @discardableResult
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
