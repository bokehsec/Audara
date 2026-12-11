import XCTest
import CoreData
@testable import Audara

@MainActor
final class SerialPodcastOrderingTests: XCTestCase {
    private var persistenceController: PersistenceController!
    private var viewContext: NSManagedObjectContext!
    private var podcastService: PodcastService!

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        viewContext = persistenceController.viewContext
        podcastService = PodcastService(persistenceController: persistenceController)
    }

    override func tearDown() {
        podcastService = nil
        viewContext = nil
        persistenceController = nil
        super.tearDown()
    }

    func testIsSerialHonorsExplicitTypeAndNumberingFallback() {
        let explicitSerial = makePodcast(title: "Explicit Serial", showType: "serial")
        makeEpisode(podcast: explicitSerial, title: "Episode 1", pubDate: date(day: 1), season: 1, episodeNumber: 1)

        let numberingFallback = makePodcast(title: "Numbered", showType: nil)
        let numberedEpisode = makeEpisode(
            podcast: numberingFallback,
            title: "Episode 2",
            pubDate: date(day: 2),
            season: 1,
            episodeNumber: 2
        )

        let explicitEpisodic = makePodcast(title: "Explicit Episodic", showType: "episodic")
        makeEpisode(
            podcast: explicitEpisodic,
            title: "Episode 3",
            pubDate: date(day: 3),
            season: 1,
            episodeNumber: 3
        )

        let plainPodcast = makePodcast(title: "Plain", showType: nil)
        makeEpisode(podcast: plainPodcast, title: "Trailer", pubDate: date(day: 4))

        XCTAssertTrue(PodcastEpisodeOrdering.isSerial(podcast: explicitSerial))
        XCTAssertTrue(PodcastEpisodeOrdering.isSerial(podcast: numberingFallback))
        XCTAssertFalse(PodcastEpisodeOrdering.isSerial(podcast: explicitEpisodic))
        XCTAssertFalse(PodcastEpisodeOrdering.isSerial(podcast: plainPodcast))
        XCTAssertTrue(PodcastEpisodeOrdering.isSerial(episode: numberedEpisode))
    }

    func testIsSerialUsingStoreMatchesRelationshipScan() throws {
        let explicitSerial = makePodcast(title: "Explicit Serial", showType: "serial")
        makeEpisode(podcast: explicitSerial, title: "Episode 1", pubDate: date(day: 1))
        let numbered = makePodcast(title: "Numbered", showType: nil)
        makeEpisode(podcast: numbered, title: "Plain", pubDate: date(day: 2))
        makeEpisode(podcast: numbered, title: "Numbered", pubDate: date(day: 3), season: nil, episodeNumber: 4)
        let explicitEpisodic = makePodcast(title: "Explicit Episodic", showType: "episodic")
        makeEpisode(podcast: explicitEpisodic, title: "Episode 3", pubDate: date(day: 3), season: 1, episodeNumber: 3)
        let plain = makePodcast(title: "Plain", showType: nil)
        makeEpisode(podcast: plain, title: "Trailer", pubDate: date(day: 4))
        let empty = makePodcast(title: "Empty", showType: nil)

        // Unsaved and saved stores must give the same answer as the full scan.
        for _ in 0..<2 {
            for podcast in [explicitSerial, numbered, explicitEpisodic, plain, empty] {
                XCTAssertEqual(
                    PodcastEpisodeOrdering.isSerialUsingStore(podcast: podcast),
                    PodcastEpisodeOrdering.isSerial(podcast: podcast),
                    podcast.title ?? ""
                )
            }
            try viewContext.save()
        }
    }

    func testOrderedEpisodesSortsSerialBySeasonEpisodeThenDate() {
        let podcast = makePodcast(title: "Serial Show", showType: "serial")
        let laterPubDate = makeEpisode(
            podcast: podcast,
            title: "S1E1",
            pubDate: date(day: 5),
            season: 1,
            episodeNumber: 1
        )
        let earlierPubDate = makeEpisode(
            podcast: podcast,
            title: "S1E2",
            pubDate: date(day: 1),
            season: 1,
            episodeNumber: 2
        )
        let secondSeason = makeEpisode(
            podcast: podcast,
            title: "S2E1",
            pubDate: date(day: 2),
            season: 2,
            episodeNumber: 1
        )

        let ordered = PodcastEpisodeOrdering.orderedEpisodes(for: podcast)

        XCTAssertEqual(ordered.map(\.objectID), [laterPubDate, earlierPubDate, secondSeason].map(\.objectID))
    }

    func testOrderedEpisodesSortsEpisodicNewestFirst() {
        let podcast = makePodcast(title: "News Show", showType: "episodic")
        let oldest = makeEpisode(podcast: podcast, title: "Old", pubDate: date(day: 1))
        let middle = makeEpisode(podcast: podcast, title: "Middle", pubDate: date(day: 2))
        let newest = makeEpisode(podcast: podcast, title: "New", pubDate: date(day: 3))

        let ordered = PodcastEpisodeOrdering.orderedEpisodes(for: podcast)

        XCTAssertEqual(ordered.map(\.objectID), [newest, middle, oldest].map(\.objectID))
    }

    func testOrderedPreviewEpisodesSortsSerialBySeasonEpisodeThenDate() {
        let first = PreviewEpisode(
            id: "s1e1",
            title: "S1E1",
            description: nil,
            pubDate: date(day: 5),
            duration: 0,
            enclosureURL: "https://example.com/1.mp3",
            artworkURL: nil,
            seasonNumber: 1,
            episodeNumber: 1
        )
        let second = PreviewEpisode(
            id: "s1e2",
            title: "S1E2",
            description: nil,
            pubDate: date(day: 1),
            duration: 0,
            enclosureURL: "https://example.com/2.mp3",
            artworkURL: nil,
            seasonNumber: 1,
            episodeNumber: 2
        )
        let third = PreviewEpisode(
            id: "s2e1",
            title: "S2E1",
            description: nil,
            pubDate: date(day: 2),
            duration: 0,
            enclosureURL: "https://example.com/3.mp3",
            artworkURL: nil,
            seasonNumber: 2,
            episodeNumber: 1
        )

        let ordered = PodcastEpisodeOrdering.orderedPreviewEpisodes(
            [second, third, first],
            showType: "serial"
        )

        XCTAssertEqual(ordered.map(\.id), ["s1e1", "s1e2", "s2e1"])
    }

    func testOrderedPreviewEpisodesUsesNumberingFallbackWhenShowTypeMissing() {
        let first = PreviewEpisode(
            id: "s1e1",
            title: "S1E1",
            description: nil,
            pubDate: date(day: 3),
            duration: 0,
            enclosureURL: "https://example.com/1.mp3",
            artworkURL: nil,
            seasonNumber: 1,
            episodeNumber: 1
        )
        let second = PreviewEpisode(
            id: "s1e2",
            title: "S1E2",
            description: nil,
            pubDate: date(day: 1),
            duration: 0,
            enclosureURL: "https://example.com/2.mp3",
            artworkURL: nil,
            seasonNumber: 1,
            episodeNumber: 2
        )

        let ordered = PodcastEpisodeOrdering.orderedPreviewEpisodes(
            [second, first],
            showType: nil
        )

        XCTAssertEqual(ordered.map(\.id), ["s1e1", "s1e2"])
    }

    func testSerialContextLabelFormatsAvailableMetadata() {
        let serialPodcast = makePodcast(title: "Serial Labels", showType: "serial")
        let seasonEpisode = makeEpisode(
            podcast: serialPodcast,
            title: "Both",
            pubDate: date(day: 1),
            season: 1,
            episodeNumber: 3
        )
        let episodeOnly = makeEpisode(
            podcast: serialPodcast,
            title: "Episode Only",
            pubDate: date(day: 2),
            season: nil,
            episodeNumber: 5
        )
        let seasonOnly = makeEpisode(
            podcast: serialPodcast,
            title: "Season Only",
            pubDate: date(day: 3),
            season: 2,
            episodeNumber: nil
        )
        let unnumbered = makeEpisode(
            podcast: serialPodcast,
            title: "No Number",
            pubDate: date(day: 4),
            season: nil,
            episodeNumber: nil
        )

        let explicitEpisodic = makePodcast(title: "Episode Labels", showType: "episodic")
        let numberedEpisodic = makeEpisode(
            podcast: explicitEpisodic,
            title: "Should Hide",
            pubDate: date(day: 5),
            season: 4,
            episodeNumber: 2
        )

        XCTAssertEqual(PodcastEpisodeOrdering.serialContextLabel(for: seasonEpisode), "S1 E3")
        XCTAssertEqual(PodcastEpisodeOrdering.serialContextLabel(for: episodeOnly), "E5")
        XCTAssertEqual(PodcastEpisodeOrdering.serialContextLabel(for: seasonOnly), "Season 2")
        XCTAssertNil(PodcastEpisodeOrdering.serialContextLabel(for: unnumbered))
        XCTAssertNil(PodcastEpisodeOrdering.serialContextLabel(for: numberedEpisodic))
    }

    func testSerialContextLabelWithPrecomputedIsSerialMatchesRelationshipScan() {
        let serialPodcast = makePodcast(title: "Precomputed Labels", showType: "serial")
        let seasonEpisode = makeEpisode(podcast: serialPodcast, title: "S1E3", pubDate: date(day: 1), season: 1, episodeNumber: 3)
        let episodeOnly = makeEpisode(podcast: serialPodcast, title: "E5", pubDate: date(day: 2), season: nil, episodeNumber: 5)
        let seasonOnly = makeEpisode(podcast: serialPodcast, title: "Season 2", pubDate: date(day: 3), season: 2, episodeNumber: nil)
        let unnumbered = makeEpisode(podcast: serialPodcast, title: "No Number", pubDate: date(day: 4), season: nil, episodeNumber: nil)

        let isSerial = PodcastEpisodeOrdering.isSerial(podcast: serialPodcast)
        XCTAssertTrue(isSerial)
        for episode in [seasonEpisode, episodeOnly, seasonOnly, unnumbered] {
            XCTAssertEqual(
                PodcastEpisodeOrdering.serialContextLabel(for: episode, isSerial: isSerial),
                PodcastEpisodeOrdering.serialContextLabel(for: episode)
            )
        }
        XCTAssertEqual(PodcastEpisodeOrdering.serialContextLabel(for: seasonEpisode, isSerial: true), "S1 E3")
        XCTAssertEqual(PodcastEpisodeOrdering.serialContextLabel(for: episodeOnly, isSerial: true), "E5")
        XCTAssertEqual(PodcastEpisodeOrdering.serialContextLabel(for: seasonOnly, isSerial: true), "Season 2")
        XCTAssertNil(PodcastEpisodeOrdering.serialContextLabel(for: unnumbered, isSerial: true))
        XCTAssertNil(PodcastEpisodeOrdering.serialContextLabel(for: seasonEpisode, isSerial: false))
    }

    func testDisplaySectionsUsesEpisodesWhenNoSeasonNumbersExist() {
        let podcast = makePodcast(title: "Numbered Only", showType: "serial")
        let first = makeEpisode(
            podcast: podcast,
            title: "Episode 1",
            pubDate: date(day: 1),
            season: nil,
            episodeNumber: 1
        )
        let second = makeEpisode(
            podcast: podcast,
            title: "Episode 2",
            pubDate: date(day: 2),
            season: nil,
            episodeNumber: 2
        )

        let sections = PodcastEpisodeOrdering.displaySections(
            for: [first, second],
            showType: podcast.showType,
            isSearching: false
        )

        XCTAssertEqual(sections.map(\.title), ["Episodes"])
        XCTAssertEqual(sections.first?.items.map(\.objectID), [first, second].map(\.objectID))
    }

    func testDisplaySectionsGroupsSubscribedEpisodesBySeasonAndLeavesUngroupedAtEnd() {
        let podcast = makePodcast(title: "Seasoned", showType: "serial")
        let secondSeason = makeEpisode(
            podcast: podcast,
            title: "S2E1",
            pubDate: date(day: 3),
            season: 2,
            episodeNumber: 1
        )
        let trailer = makeEpisode(
            podcast: podcast,
            title: "Trailer",
            pubDate: date(day: 4),
            season: nil,
            episodeNumber: nil
        )
        let firstSeason = makeEpisode(
            podcast: podcast,
            title: "S1E1",
            pubDate: date(day: 1),
            season: 1,
            episodeNumber: 1
        )

        let sections = PodcastEpisodeOrdering.displaySections(
            for: [secondSeason, trailer, firstSeason],
            showType: podcast.showType,
            isSearching: false
        )

        XCTAssertEqual(sections.map(\.title), ["Season 2", "Season 1", "Episodes"])
        XCTAssertEqual(sections[0].items.map(\.objectID), [secondSeason].map(\.objectID))
        XCTAssertEqual(sections[1].items.map(\.objectID), [firstSeason].map(\.objectID))
        XCTAssertEqual(sections[2].items.map(\.objectID), [trailer].map(\.objectID))
    }

    func testDisplaySectionsUsesEpisodesForPreviewEpisodesWithoutSeasonNumbers() {
        let first = PreviewEpisode(
            id: "e1",
            title: "Episode 1",
            description: nil,
            pubDate: date(day: 1),
            duration: 0,
            enclosureURL: "https://example.com/1.mp3",
            artworkURL: nil,
            seasonNumber: nil,
            episodeNumber: 1
        )
        let second = PreviewEpisode(
            id: "e2",
            title: "Episode 2",
            description: nil,
            pubDate: date(day: 2),
            duration: 0,
            enclosureURL: "https://example.com/2.mp3",
            artworkURL: nil,
            seasonNumber: nil,
            episodeNumber: 2
        )

        let sections = PodcastEpisodeOrdering.displaySections(
            for: [first, second],
            showType: "serial",
            isSearching: false
        )

        XCTAssertEqual(sections.map(\.title), ["Episodes"])
        XCTAssertEqual(sections.first?.items.map(\.id), ["e1", "e2"])
    }

    func testDisplaySectionsGroupsPreviewEpisodesBySeasonAndTrailingEpisodes() {
        let seasonTwo = PreviewEpisode(
            id: "s2e1",
            title: "Season 2",
            description: nil,
            pubDate: date(day: 3),
            duration: 0,
            enclosureURL: "https://example.com/3.mp3",
            artworkURL: nil,
            seasonNumber: 2,
            episodeNumber: 1
        )
        let bonus = PreviewEpisode(
            id: "bonus",
            title: "Bonus",
            description: nil,
            pubDate: date(day: 4),
            duration: 0,
            enclosureURL: "https://example.com/4.mp3",
            artworkURL: nil,
            seasonNumber: nil,
            episodeNumber: nil
        )
        let seasonOne = PreviewEpisode(
            id: "s1e1",
            title: "Season 1",
            description: nil,
            pubDate: date(day: 1),
            duration: 0,
            enclosureURL: "https://example.com/1.mp3",
            artworkURL: nil,
            seasonNumber: 1,
            episodeNumber: 1
        )

        let sections = PodcastEpisodeOrdering.displaySections(
            for: [seasonTwo, bonus, seasonOne],
            showType: "serial",
            isSearching: false
        )

        XCTAssertEqual(sections.map(\.title), ["Season 2", "Season 1", "Episodes"])
        XCTAssertEqual(sections[0].items.map(\.id), ["s2e1"])
        XCTAssertEqual(sections[1].items.map(\.id), ["s1e1"])
        XCTAssertEqual(sections[2].items.map(\.id), ["bonus"])
    }

    func testDisplaySectionsUsesEpisodesForEpisodicPodcastEvenWithSeasonMetadata() {
        let podcast = makePodcast(title: "Magazine Show", showType: "episodic")
        let first = makeEpisode(
            podcast: podcast,
            title: "Issue 1",
            pubDate: date(day: 1),
            season: 1,
            episodeNumber: 1
        )
        let second = makeEpisode(
            podcast: podcast,
            title: "Issue 2",
            pubDate: date(day: 2),
            season: 2,
            episodeNumber: 1
        )

        let sections = PodcastEpisodeOrdering.displaySections(
            for: [first, second],
            showType: podcast.showType,
            isSearching: false
        )

        XCTAssertEqual(sections.map(\.title), ["Episodes"])
        XCTAssertEqual(sections.first?.items.map(\.objectID), [first, second].map(\.objectID))
    }

    func testDisplaySectionsSearchFlattensSerialSubscribedEpisodes() {
        let podcast = makePodcast(title: "Serial Search", showType: "serial")
        let first = makeEpisode(
            podcast: podcast,
            title: "S1E1",
            pubDate: date(day: 1),
            season: 1,
            episodeNumber: 1
        )
        let second = makeEpisode(
            podcast: podcast,
            title: "S2E1",
            pubDate: date(day: 2),
            season: 2,
            episodeNumber: 1
        )

        let sections = PodcastEpisodeOrdering.displaySections(
            for: [first, second],
            showType: podcast.showType,
            isSearching: true
        )

        XCTAssertEqual(sections.map(\.title), ["Episodes"])
        XCTAssertEqual(sections.first?.items.map(\.objectID), [first, second].map(\.objectID))
    }

    func testDisplaySectionsSearchFlattensSerialPreviewEpisodes() {
        let first = PreviewEpisode(
            id: "s1e1",
            title: "S1E1",
            description: nil,
            pubDate: date(day: 1),
            duration: 0,
            enclosureURL: "https://example.com/1.mp3",
            artworkURL: nil,
            seasonNumber: 1,
            episodeNumber: 1
        )
        let second = PreviewEpisode(
            id: "s2e1",
            title: "S2E1",
            description: nil,
            pubDate: date(day: 2),
            duration: 0,
            enclosureURL: "https://example.com/2.mp3",
            artworkURL: nil,
            seasonNumber: 2,
            episodeNumber: 1
        )

        let sections = PodcastEpisodeOrdering.displaySections(
            for: [first, second],
            showType: "serial",
            isSearching: true
        )

        XCTAssertEqual(sections.map(\.title), ["Episodes"])
        XCTAssertEqual(sections.first?.items.map(\.id), ["s1e1", "s2e1"])
    }

    func testDisplaySectionsSingleSeasonSerialKeepsSeasonHeader() {
        let podcast = makePodcast(title: "One Season", showType: "serial")
        let first = makeEpisode(
            podcast: podcast,
            title: "S1E1",
            pubDate: date(day: 1),
            season: 1,
            episodeNumber: 1
        )
        let second = makeEpisode(
            podcast: podcast,
            title: "S1E2",
            pubDate: date(day: 2),
            season: 1,
            episodeNumber: 2
        )

        let sections = PodcastEpisodeOrdering.displaySections(
            for: [first, second],
            showType: podcast.showType,
            isSearching: false
        )

        XCTAssertEqual(sections.map(\.title), ["Season 1"])
        XCTAssertEqual(sections.first?.items.map(\.objectID), [first, second].map(\.objectID))
    }

    func testDisplaySectionsEmptyInputReturnsNoSections() {
        let subscribedSections = PodcastEpisodeOrdering.displaySections(
            for: [Episode](),
            showType: "serial",
            isSearching: false
        )
        let previewSections = PodcastEpisodeOrdering.displaySections(
            for: [PreviewEpisode](),
            showType: "serial",
            isSearching: false
        )

        XCTAssertTrue(subscribedSections.isEmpty)
        XCTAssertTrue(previewSections.isEmpty)
    }

    func testNextUnplayedEpisodeUsesSerialOrder() {
        let podcast = makePodcast(title: "Story", showType: "serial")
        let first = makeEpisode(
            podcast: podcast,
            title: "Episode 1",
            pubDate: date(day: 10),
            season: 1,
            episodeNumber: 1
        )
        let second = makeEpisode(
            podcast: podcast,
            title: "Episode 2",
            pubDate: date(day: 1),
            season: 1,
            episodeNumber: 2
        )
        let third = makeEpisode(
            podcast: podcast,
            title: "Episode 3",
            pubDate: date(day: 2),
            season: 1,
            episodeNumber: 3,
            isPlayed: true
        )

        XCTAssertEqual(podcastService.nextUnplayedEpisode(after: first)?.objectID, second.objectID)
        XCTAssertNil(podcastService.nextUnplayedEpisode(after: second))
        XCTAssertNil(podcastService.nextUnplayedEpisode(after: third))
    }

    func testNextUnplayedEpisodeUsesChronologicalPlaybackForEpisodic() {
        let podcast = makePodcast(title: "Weekly Updates", showType: "episodic")
        let oldest = makeEpisode(
            podcast: podcast,
            title: "Week 1",
            pubDate: date(day: 1),
            isPlayed: true
        )
        let middle = makeEpisode(
            podcast: podcast,
            title: "Week 2",
            pubDate: date(day: 2)
        )
        let newest = makeEpisode(
            podcast: podcast,
            title: "Week 3",
            pubDate: date(day: 3)
        )

        XCTAssertEqual(podcastService.nextUnplayedEpisode(after: oldest)?.objectID, middle.objectID)
        XCTAssertEqual(podcastService.nextUnplayedEpisode(after: middle)?.objectID, newest.objectID)
    }

    private func makePodcast(title: String, showType: String?) -> Podcast {
        let podcast = Podcast(context: viewContext)
        podcast.id = UUID()
        podcast.title = title
        podcast.showType = showType
        podcast.feedURL = "https://example.com/\(podcast.id?.uuidString ?? UUID().uuidString).xml"
        podcast.subscribed = Date()
        podcast.includeInOnDeck = true
        return podcast
    }

    @discardableResult
    private func makeEpisode(
        podcast: Podcast,
        title: String,
        pubDate: Date,
        season: Int? = nil,
        episodeNumber: Int? = nil,
        isPlayed: Bool = false
    ) -> Episode {
        let episode = Episode(context: viewContext)
        episode.id = UUID()
        episode.title = title
        episode.guid = "guid-\(episode.id?.uuidString ?? UUID().uuidString)"
        episode.pubDate = pubDate
        episode.dateAdded = pubDate
        episode.enclosureURL = "https://example.com/\(episode.id?.uuidString ?? UUID().uuidString).mp3"
        episode.isPlayed = isPlayed
        episode.isNew = !isPlayed
        episode.seasonNumber = season.map { NSNumber(value: $0) }
        episode.episodeNumber = episodeNumber.map { NSNumber(value: $0) }
        episode.podcast = podcast
        return episode
    }

    private func date(day: Int) -> Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 1, day: day))!
    }
}
