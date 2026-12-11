import XCTest
@testable import Audara

@MainActor
final class DiscoverySearchDedupeTests: XCTestCase {

    private func podcast(_ id: Int, _ title: String, feed: String, art: String?) -> DiscoveredPodcast {
        DiscoveredPodcast(id: id, title: title, author: "", description: "", artworkURL: art,
                          feedURL: feed, categories: nil, lastUpdateTime: nil)
    }

    func testSameFeedCollapsesToTheEntryWithArtwork() {
        let results = PodcastDiscoveryViewModel.deduplicated([
            podcast(1, "99% Invisible", feed: "https://feeds.example.com/99pi", art: nil),
            podcast(2, "The 99% Invisible Breakdown", feed: "https://feeds.example.com/breakdown", art: "https://img/b.jpg"),
            podcast(3, "99% Invisible", feed: "http://FEEDS.example.com/99pi/", art: "https://img/a.jpg"),
        ])
        XCTAssertEqual(results.map(\.id), [3, 2], "the artwork entry takes the first entry's position")
        XCTAssertEqual(results.first?.artworkURL, "https://img/a.jpg")
    }

    func testFirstEntryWinsWhenBothHaveArtworkOrNeitherDoes() {
        let both = PodcastDiscoveryViewModel.deduplicated([
            podcast(1, "A", feed: "https://x/a", art: "https://img/1.jpg"),
            podcast(2, "A", feed: "https://x/a", art: "https://img/2.jpg"),
        ])
        XCTAssertEqual(both.map(\.id), [1])
        let neither = PodcastDiscoveryViewModel.deduplicated([
            podcast(1, "A", feed: "https://x/a", art: nil),
            podcast(2, "A", feed: "https://x/a", art: "  "),
        ])
        XCTAssertEqual(neither.map(\.id), [1])
    }

    func testSamePodcastIdCollapsesEvenWithDifferentFeedText() {
        let results = PodcastDiscoveryViewModel.deduplicated([
            podcast(7, "Show", feed: "https://x/feed?utm_source=a", art: nil),
            podcast(7, "Show", feed: "https://y/feed", art: "https://img/s.jpg"),
        ])
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.artworkURL, "https://img/s.jpg")
    }

    func testSameTitleAndAuthorUnderTwoFeedAddressesCollapses() {
        func show(_ id: Int, feed: String, art: String?) -> DiscoveredPodcast {
            DiscoveredPodcast(id: id, title: "99% Invisible", author: "Roman Mars", description: "", artworkURL: art,
                              feedURL: feed, categories: nil, lastUpdateTime: nil)
        }
        let results = PodcastDiscoveryViewModel.deduplicated([
            show(1, feed: "https://feeds.99percentinvisible.org/99percentinvisible", art: "https://img/a.jpg"),
            show(2, feed: "https://feeds.simplecast.com/BqbsxVfO", art: nil),
        ])
        XCTAssertEqual(results.map(\.id), [1])
        // Same title with a different author is a different show.
        let other = DiscoveredPodcast(id: 3, title: "99% Invisible", author: "Someone Else", description: "", artworkURL: nil,
                                      feedURL: "https://x/other", categories: nil, lastUpdateTime: nil)
        XCTAssertEqual(PodcastDiscoveryViewModel.deduplicated([show(1, feed: "https://a/a", art: nil), other]).count, 2)
    }

    func testDistinctShowsAndOrderAreKept() {
        let input = [
            podcast(1, "A", feed: "https://x/a", art: nil),
            podcast(2, "B", feed: "https://x/b", art: nil),
            podcast(3, "C", feed: "https://x/c", art: nil),
        ]
        XCTAssertEqual(PodcastDiscoveryViewModel.deduplicated(input).map(\.id), [1, 2, 3])
        XCTAssertEqual(PodcastDiscoveryViewModel.deduplicated([]).count, 0)
    }
}
