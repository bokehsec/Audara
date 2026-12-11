import XCTest
import CoreData
@testable import Audara

@MainActor
final class PinePodsMatchingTests: XCTestCase {
    private var persistence: PersistenceController!
    private var context: NSManagedObjectContext!

    override func setUp() {
        persistence = PersistenceController(inMemory: true)
        context = persistence.viewContext
    }

    override func tearDown() {
        context = nil
        persistence = nil
    }

    // MARK: Feed normalisation

    func testFeedKeyIgnoresSchemeCaseSlashAndFragment() {
        let variants = [
            "https://Feeds.Example.com/show",
            "http://feeds.example.com/show/",
            "https://feeds.example.com:443/show#top",
            "  HTTP://FEEDS.EXAMPLE.COM/show  "
        ]
        let keys = Set(variants.map(PinePodsNormalizer.feedKey))
        XCTAssertEqual(keys, ["feeds.example.com/show"])
    }

    func testFeedKeyKeepsPathCaseQueryAndNonDefaultPort() {
        XCTAssertNotEqual(PinePodsNormalizer.feedKey("https://x.com/Show"), PinePodsNormalizer.feedKey("https://x.com/show"))
        XCTAssertEqual(PinePodsNormalizer.feedKey("https://x.com/feed?id=3"), "x.com/feed?id=3")
        XCTAssertNotEqual(PinePodsNormalizer.feedKey("https://x.com/feed?id=3"), PinePodsNormalizer.feedKey("https://x.com/feed?id=4"))
        XCTAssertEqual(PinePodsNormalizer.feedKey("http://x.com:8080/f"), "x.com:8080/f")
    }

    func testTitleAndDayKeys() {
        XCTAssertEqual(PinePodsNormalizer.titleKey("  Don\u{2019}t  Panic\n"), PinePodsNormalizer.titleKey("don't panic"))
        XCTAssertEqual(PinePodsNormalizer.titleKey("Café"), PinePodsNormalizer.titleKey("cafe"))
        // 23:30 UTC and 00:30 UTC next day are different days.
        let a = ISO8601DateFormatter().date(from: "2026-12-08T23:30:00Z")
        let b = ISO8601DateFormatter().date(from: "2026-12-09T00:30:00Z")
        XCTAssertEqual(PinePodsNormalizer.dayKey(a), "2026-12-08")
        XCTAssertEqual(PinePodsNormalizer.dayKey(b), "2026-12-09")
    }

    // MARK: Show matching

    func testShowMatchingByFeed() throws {
        let a = PinePodsTestLibrary.makePodcast(context, feed: "http://feeds.simplecast.com/BqbsxVfO", title: "99pi")
        let b = PinePodsTestLibrary.makePodcast(context, feed: "https://local.only/feed", title: "Local")
        try context.save()
        let remote = [
            PinePodsPodcast(podcastID: 2, name: "99% Invisible", feedURL: "https://feeds.simplecast.com/BqbsxVfO/", author: nil, episodeCount: 1),
            PinePodsPodcast(podcastID: 9, name: "Not subscribed", feedURL: "https://other.example/feed", author: nil, episodeCount: 1),
            PinePodsPodcast(podcastID: 10, name: "No feed", feedURL: nil, author: nil, episodeCount: 0)
        ]
        let matches = PinePodsShowMatcher.match(
            remote: remote,
            local: [a, b].map { .init(id: $0.objectID, feedURL: $0.feedURL ?? "") })
        XCTAssertEqual(matches, [a.objectID: 2])
    }

    func testApplyShowMatchesCreatesRefreshesAndRemovesLinks() throws {
        let a = PinePodsTestLibrary.makePodcast(context, feed: "https://a.example/feed")
        let b = PinePodsTestLibrary.makePodcast(context, feed: "https://b.example/feed")
        try context.save()
        let repository = PinePodsLinkRepository(context: context)

        repository.applyShowMatches([a.objectID: 1, b.objectID: 2], connectionID: "c")
        try context.save()
        XCTAssertEqual(repository.matchedShowCount(connectionID: "c"), 2)
        XCTAssertEqual(a.pinepodsLink?.remotePodcastID, 1)

        // b vanished from the server; a was re-added under a new server ID.
        repository.applyShowMatches([a.objectID: 5], connectionID: "c")
        try context.save()
        XCTAssertEqual(repository.matchedShowCount(connectionID: "c"), 1)
        XCTAssertEqual(a.pinepodsLink?.remotePodcastID, 5)
        XCTAssertNil(b.pinepodsLink)
    }

    // MARK: Episode matching

    private func record(url: String? = nil, title: String? = nil, pub: Date? = nil) -> PinePodsEpisodeRecord {
        PinePodsEpisodeRecord(episodeID: 1, title: title, pubDate: pub, audioURL: url, duration: nil,
                              listenDuration: nil, completed: false, podcastName: nil, listenDate: nil, podcastID: nil, feedURL: nil)
    }

    func testEpisodeMatchByExactAudioURL() {
        let show = PinePodsTestLibrary.makePodcast(context)
        let one = PinePodsTestLibrary.makeEpisode(context, in: show, title: "One", url: "https://cdn/1.mp3")
        let two = PinePodsTestLibrary.makeEpisode(context, in: show, title: "Two", url: "https://cdn/2.mp3")
        let index = PinePodsEpisodeIndex(episodes: [one, two])
        XCTAssertTrue(index.match(record(url: "https://cdn/2.mp3", title: "Wrong title")) === two)
        XCTAssertNil(index.match(record(url: "https://cdn/3.mp3")))
    }

    func testEpisodeFallbackByTitleAndDay() {
        let show = PinePodsTestLibrary.makePodcast(context)
        let pub = ISO8601DateFormatter().date(from: "2026-12-08T11:00:00Z")!
        let ep = PinePodsTestLibrary.makeEpisode(context, in: show, title: "Don\u{2019}t Panic", url: "https://cdn/redirect/1.mp3", pubDate: pub)
        let index = PinePodsEpisodeIndex(episodes: [ep])
        let sameDay = ISO8601DateFormatter().date(from: "2026-12-08T09:00:00Z")
        XCTAssertTrue(index.match(record(url: "https://other/1.mp3", title: "don't panic", pub: sameDay)) === ep)
        let nextDay = ISO8601DateFormatter().date(from: "2026-12-09T09:00:00Z")
        XCTAssertNil(index.match(record(url: "https://other/1.mp3", title: "don't panic", pub: nextDay)))
        XCTAssertNil(index.match(record(url: "https://other/1.mp3", title: nil, pub: sameDay)))
    }

    func testAmbiguousTitleDayIsNotAMatch() {
        let show = PinePodsTestLibrary.makePodcast(context)
        let pub = ISO8601DateFormatter().date(from: "2026-12-08T11:00:00Z")!
        let a = PinePodsTestLibrary.makeEpisode(context, in: show, title: "Rerun", url: "https://cdn/a.mp3", pubDate: pub)
        let b = PinePodsTestLibrary.makeEpisode(context, in: show, title: "Rerun", url: "https://cdn/b.mp3", pubDate: pub)
        let index = PinePodsEpisodeIndex(episodes: [a, b])
        XCTAssertNil(index.match(record(url: "https://other/x.mp3", title: "Rerun", pub: pub)))
        XCTAssertTrue(index.match(record(url: "https://cdn/b.mp3")) === b)
    }
}
