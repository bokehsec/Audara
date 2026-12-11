import XCTest
import UIKit
import CoreData
@testable import Audara

/// The artwork rule shared by rows, Episode Details, Home, the players and the
/// lock screen: an episode's own artwork wins when it differs from the show's,
/// and the show's artwork covers loading, failure and episodes without their own.
@MainActor
final class EpisodeArtworkSelectionTests: XCTestCase {

    private let showURL = "https://cdn.example.com/show.jpg"
    private let episodeURL = "https://cdn.example.com/episode-42.jpg"

    override func setUp() {
        super.setUp()
        ArtworkCache.shared.reset()
    }

    override func tearDown() {
        ArtworkCache.shared.reset()
        super.tearDown()
    }

    // MARK: - Resolution rule

    func testEpisodeArtworkThatDiffersFromShowIsUsed() {
        let showData = makeImageData(side: 8)
        let selection = EpisodeArtworkSelection.resolve(
            episodeArtworkURL: episodeURL, showArtworkURL: showURL, showArtworkData: showData
        )
        XCTAssertEqual(selection.episodeURL, episodeURL)
        // Show artwork stays available as the loading/failure fallback.
        XCTAssertEqual(selection.showData, showData)
        XCTAssertEqual(selection.showURL, showURL)
    }

    func testEpisodeArtworkSameAsShowIsIgnored() {
        let selection = EpisodeArtworkSelection.resolve(
            episodeArtworkURL: showURL, showArtworkURL: showURL, showArtworkData: makeImageData(side: 8)
        )
        XCTAssertNil(selection.episodeURL)
        XCTAssertEqual(selection.showURL, showURL)
    }

    func testEpisodeArtworkSameAsShowIgnoresSchemeHostCaseAndWhitespace() {
        let selection = EpisodeArtworkSelection.resolve(
            episodeArtworkURL: "  http://CDN.example.com/show.jpg\n", showArtworkURL: showURL, showArtworkData: nil
        )
        XCTAssertNil(selection.episodeURL)
    }

    func testEpisodeWithoutOwnArtworkUsesShowArtwork() {
        for missing in [nil, "", "   "] as [String?] {
            let selection = EpisodeArtworkSelection.resolve(
                episodeArtworkURL: missing, showArtworkURL: showURL, showArtworkData: nil
            )
            XCTAssertNil(selection.episodeURL)
            XCTAssertEqual(selection.showURL, showURL)
        }
    }

    func testEpisodeArtworkIsKeptWhenShowHasNoLink() {
        let selection = EpisodeArtworkSelection.resolve(
            episodeArtworkURL: episodeURL, showArtworkURL: nil, showArtworkData: nil
        )
        XCTAssertEqual(selection.episodeURL, episodeURL)
    }

    func testEmptyShowDataIsTreatedAsMissing() {
        let selection = EpisodeArtworkSelection.resolve(
            episodeArtworkURL: nil, showArtworkURL: showURL, showArtworkData: Data()
        )
        XCTAssertNil(selection.showData)
    }

    func testDisplayPrefersEpisodeImageAndFallsBackToShowImage() {
        let show = UIImage()
        let episode = UIImage()
        XCTAssertTrue(EpisodeArtworkDisplay.image(episodeImage: episode, showImage: show) === episode)
        XCTAssertTrue(EpisodeArtworkDisplay.image(episodeImage: nil, showImage: show) === show)
        XCTAssertNil(EpisodeArtworkDisplay.image(episodeImage: nil, showImage: nil))
    }

    // MARK: - Row snapshots (stored show artwork must not hide episode artwork)

    func testRowSnapshotKeepsEpisodeArtworkAfterShowArtworkIsStored() {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.artworkURL = showURL
        podcast.artworkData = makeImageData(side: 8)
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.podcast = podcast
        episode.artworkURL = episodeURL

        let snapshot = EpisodePresentationSnapshot.capture(episode)
        XCTAssertEqual(snapshot.episodeArtworkURL, episodeURL)
        XCTAssertEqual(snapshot.artworkData, podcast.artworkData)
        XCTAssertEqual(snapshot.artworkURL, showURL)

        let home = ContinueListeningArtworkSnapshot.capture(episode)
        XCTAssertEqual(home.episodeURL, episodeURL)
        XCTAssertEqual(home.url, showURL)

        episode.artworkURL = showURL
        XCTAssertNil(EpisodePresentationSnapshot.capture(episode).episodeArtworkURL)
        XCTAssertNil(ContinueListeningArtworkSnapshot.capture(episode).episodeURL)
    }

    // MARK: - Player loading

    func testPlayerShowsEpisodeArtworkWhenItLoads() async {
        let loader = PlayerArtworkLoader(
            showKey: "show-\(UUID())", showData: makeImageData(side: 8), showURL: nil,
            episodeURL: URL(string: episodeURL)
        )
        let episodeBytes = makeImageData(side: 16)
        var updates: [CGSize] = []
        await loader.load(fetch: { _ in episodeBytes }) { image, _ in updates.append(image.size) }
        XCTAssertEqual(updates.last, CGSize(width: 16, height: 16), "Episode artwork must end up on screen")
    }

    func testPlayerFallsBackToShowArtworkWhenEpisodeArtworkFails() async {
        let loader = PlayerArtworkLoader(
            showKey: "show-\(UUID())", showData: makeImageData(side: 8), showURL: nil,
            episodeURL: URL(string: episodeURL)
        )
        var updates: [CGSize] = []
        await loader.load(fetch: { _ in nil }) { image, _ in updates.append(image.size) }
        XCTAssertEqual(updates, [CGSize(width: 8, height: 8)], "Show artwork must remain when episode artwork fails")
    }

    func testPlayerLoadsShowArtworkFromLinkWhenNotStoredYet() async {
        // A streamed episode of a show whose image has not been stored: the player
        // must use the show's link (as rows do) instead of the grey placeholder.
        let showLink = URL(string: showURL)!
        let loader = PlayerArtworkLoader(showKey: "show-\(UUID())", showData: nil, showURL: showLink, episodeURL: nil)
        let showBytes = makeImageData(side: 8)
        let recorder = FetchRecorder()
        var updates: [CGSize] = []
        await loader.load(fetch: { url in
            await recorder.record(url)
            return url == showLink ? showBytes : nil
        }) { image, _ in updates.append(image.size) }
        let requested = await recorder.urls
        XCTAssertEqual(requested, [showLink])
        XCTAssertEqual(updates, [CGSize(width: 8, height: 8)])
    }

    func testPlayerLoaderForEpisodeUsesResolvedSelection() {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.artworkURL = showURL
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.podcast = podcast
        episode.artworkURL = episodeURL

        let loader = PlayerArtworkLoader.forPlayable(episode)
        XCTAssertEqual(loader?.episodeURL?.absoluteString, episodeURL)
        XCTAssertEqual(loader?.showURL?.absoluteString, showURL)
        XCTAssertNil(loader?.showData)

        episode.artworkURL = showURL
        XCTAssertNil(PlayerArtworkLoader.forPlayable(episode)?.episodeURL)
    }

    // MARK: - Helpers

    private func makeImageData(side: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let image = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        return image.pngData() ?? Data()
    }
}

private actor FetchRecorder {
    private(set) var urls: [URL] = []
    func record(_ url: URL) { urls.append(url) }
}
