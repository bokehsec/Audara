import XCTest
import UIKit
import CoreData
@testable import Audara

@MainActor
final class PlayerArtworkTests: XCTestCase {

    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!
    private var viewModel: PlayerViewModel!

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
        viewModel = PlayerViewModel(viewContext: context)
        ArtworkCache.shared.reset()
        AudioManager.shared.currentPlayable = nil
        AudioManager.shared.currentAudiobook = nil
    }

    override func tearDown() {
        ArtworkCache.shared.reset()
        AudioManager.shared.currentPlayable = nil
        AudioManager.shared.currentAudiobook = nil
        viewModel = nil
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    func testPlayerArtworkIdentity_UsesPodcastIdentityForEpisodesFromSamePodcast() {
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.artworkURL = "https://example.com/artwork.jpg"

        let firstEpisode = Episode(context: context)
        firstEpisode.id = UUID()
        firstEpisode.podcast = podcast

        let secondEpisode = Episode(context: context)
        secondEpisode.id = UUID()
        secondEpisode.podcast = podcast

        XCTAssertEqual(
            PlayerArtworkIdentity.cacheKey(for: firstEpisode),
            PlayerArtworkIdentity.cacheKey(for: secondEpisode)
        )
    }

    func testUpdateArtwork_WhenCacheMiss_PublishesFallbackThenArtwork() async {
        let episode = makeEpisodeWithArtwork()

        AudioManager.shared.currentPlayable = episode

        XCTAssertNil(viewModel.artworkImage)

        await waitForArtworkToLoad()

        XCTAssertNotNil(viewModel.artworkImage)
    }

    func testUpdateArtwork_WhenCacheHit_PublishesArtworkImmediately() async {
        let episode = makeEpisodeWithArtwork()

        AudioManager.shared.currentPlayable = episode
        await waitForArtworkToLoad()
        XCTAssertNotNil(viewModel.artworkImage)

        AudioManager.shared.currentPlayable = nil
        XCTAssertNil(viewModel.artworkImage)

        AudioManager.shared.currentPlayable = episode

        XCTAssertNotNil(viewModel.artworkImage)
    }

    // The first decode after the test host launches can take 1–3 s while the
    // app is still starting up, so allow a generous deadline; polling returns early.
    private func waitForArtworkToLoad(timeout: TimeInterval = 10.0) async {
        let deadline = Date().addingTimeInterval(timeout)
        while viewModel.artworkImage == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makeEpisodeWithArtwork() -> Episode {
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.artworkURL = "https://example.com/\(UUID().uuidString).jpg"
        podcast.artworkData = makeArtworkData()

        let episode = Episode(context: context)
        episode.id = UUID()
        episode.title = "Episode"
        episode.podcast = podcast
        return episode
    }

    private func makeArtworkData() -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let image = renderer.image { ctx in
            UIColor.systemOrange.setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        return image.pngData() ?? Data()
    }
}
