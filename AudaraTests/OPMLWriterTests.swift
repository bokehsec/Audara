import XCTest
@testable import Audara

final class OPMLWriterTests: XCTestCase {

    // MARK: - Helpers

    private func makePodcast(
        feedURL: String,
        title: String,
        author: String? = nil,
        description: String? = nil,
        category: String? = nil,
        language: String? = nil
    ) -> ExportedPodcast {
        ExportedPodcast(
            id: UUID(),
            feedURL: feedURL,
            title: title,
            author: author,
            description: description,
            language: language,
            category: category,
            showType: nil,
            refreshInterval: 0,
            autoDownload: false,
            syncToWatch: false,
            customSpeed: 1.0,
            retentionPolicy: "all",
            notificationsEnabled: false,
            episodes: []
        )
    }

    // MARK: - Structure

    func testProducesWellFormedOPMLParsableByFoundation() throws {
        let opml = OPMLWriter.makeOPMLData(podcasts: [
            makePodcast(feedURL: "https://example.com/feed.xml", title: "Test Show")
        ])

        // XMLParser returning true is our well-formedness gate.
        let parser = XMLParser(data: opml)
        XCTAssertTrue(parser.parse(), "Emitted OPML must be well-formed XML")
    }

    func testIncludesHeadTitleAndVersion() {
        let opml = OPMLWriter.makeOPML(
            podcasts: [makePodcast(feedURL: "https://example.com/f", title: "S")],
            title: "My Subscriptions"
        )

        XCTAssertTrue(opml.contains(#"<opml version="2.0">"#))
        XCTAssertTrue(opml.contains("<title>My Subscriptions</title>"))
        XCTAssertTrue(opml.contains("<dateCreated>"))
    }

    func testEmptyPodcastListStillProducesValidDocument() throws {
        let data = OPMLWriter.makeOPMLData(podcasts: [])
        let parser = XMLParser(data: data)
        XCTAssertTrue(parser.parse(), "An empty subscription list must still emit valid OPML")
    }

    // MARK: - Round trip against the existing parser

    func testRoundTripThroughOPMLParserPreservesFeedsAndTitles() throws {
        let podcasts = [
            makePodcast(feedURL: "https://example.com/one.xml", title: "Show One"),
            makePodcast(feedURL: "https://example.com/two.xml", title: "Show Two"),
            makePodcast(feedURL: "http://example.org/three.rss", title: "Show Three")
        ]

        let data = OPMLWriter.makeOPMLData(podcasts: podcasts)
        let parsed = try OPMLParser().parse(data)

        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed.map(\.xmlUrl), podcasts.map(\.feedURL))
        XCTAssertEqual(parsed.map { $0.title }, podcasts.map { $0.title })
    }

    func testRoundTripPreservesTitlesNeedingXMLEscaping() throws {
        let tricky = makePodcast(
            feedURL: "https://example.com/feed.xml",
            title: #"Rock & Roll: "The <Best> Show" isn't it"#
        )

        let data = OPMLWriter.makeOPMLData(podcasts: [tricky])
        let parsed = try OPMLParser().parse(data)

        XCTAssertEqual(parsed.count, 1)
        // The escaping must be transparent — the title survives verbatim.
        XCTAssertEqual(parsed.first?.title, #"Rock & Roll: "The <Best> Show" isn't it"#)
    }

    func testAmpersandIsNotDoubleEscaped() {
        let opml = OPMLWriter.makeOPML(podcasts: [
            makePodcast(feedURL: "https://example.com/f", title: "A & B")
        ])

        XCTAssertTrue(opml.contains("A &amp; B"))
        XCTAssertFalse(opml.contains("&amp;amp;"), "Ampersand must be escaped exactly once")
    }

    // MARK: - Feed URL filtering (mirrors OPMLParser acceptance rules)

    func testSkipsFeedsWithNonHTTPScheme() throws {
        let data = OPMLWriter.makeOPMLData(podcasts: [
            makePodcast(feedURL: "https://example.com/good.xml", title: "Good"),
            makePodcast(feedURL: "file:///etc/passwd", title: "Bad Scheme"),
            makePodcast(feedURL: "javascript:alert(1)", title: "Hostile")
        ])

        let parsed = try OPMLParser().parse(data)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.xmlUrl, "https://example.com/good.xml")
    }

    func testSkipsFeedsWithEmptyOrWhitespaceURL() {
        let opml = OPMLWriter.makeOPML(podcasts: [
            makePodcast(feedURL: "   ", title: "Blank"),
            makePodcast(feedURL: "", title: "Empty")
        ])

        XCTAssertFalse(opml.contains("<outline"), "Feeds without a usable URL must be omitted")
    }

    func testTrimsWhitespaceAroundFeedURL() throws {
        let data = OPMLWriter.makeOPMLData(podcasts: [
            makePodcast(feedURL: "  https://example.com/feed.xml  ", title: "Padded")
        ])

        let parsed = try OPMLParser().parse(data)
        XCTAssertEqual(parsed.first?.xmlUrl, "https://example.com/feed.xml")
    }

    // MARK: - Optional attributes

    func testOmitsEmptyOptionalAttributes() {
        let opml = OPMLWriter.makeOPML(podcasts: [
            makePodcast(feedURL: "https://example.com/f", title: "S", author: "", description: nil)
        ])

        XCTAssertFalse(opml.contains("audara:author"))
        XCTAssertFalse(opml.contains("description="))
    }

    func testIncludesPopulatedOptionalAttributes() {
        let opml = OPMLWriter.makeOPML(podcasts: [
            makePodcast(
                feedURL: "https://example.com/f",
                title: "S",
                author: "Jane Doe",
                description: "A show",
                category: "Tech",
                language: "en"
            )
        ])

        XCTAssertTrue(opml.contains(#"audara:author="Jane Doe""#))
        XCTAssertTrue(opml.contains(#"description="A show""#))
        XCTAssertTrue(opml.contains(#"category="Tech""#))
        XCTAssertTrue(opml.contains(#"language="en""#))
    }

    // MARK: - Determinism

    func testOutputIsStableForFixedInput() {
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let podcasts = [makePodcast(feedURL: "https://example.com/f", title: "S")]

        let first = OPMLWriter.makeOPML(podcasts: podcasts, dateCreated: fixedDate)
        let second = OPMLWriter.makeOPML(podcasts: podcasts, dateCreated: fixedDate)

        // Stability matters: a byte-identical backup avoids pointless iCloud churn.
        XCTAssertEqual(first, second)
    }

    func testPreservesSuppliedPodcastOrder() throws {
        let podcasts = (1...5).map {
            makePodcast(feedURL: "https://example.com/\($0).xml", title: "Show \($0)")
        }

        let data = OPMLWriter.makeOPMLData(podcasts: podcasts)
        let parsed = try OPMLParser().parse(data)

        XCTAssertEqual(parsed.map(\.xmlUrl), podcasts.map(\.feedURL))
    }
}
