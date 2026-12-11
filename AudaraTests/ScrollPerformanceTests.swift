import XCTest
import UIKit
import CoreData
import Combine
@testable import Audara

/// Scroll-performance building blocks: row-size artwork decoding, its disk cache and shared loads,
/// and the one-pass Core Data change feed that rows use instead of walking every notification.
@MainActor
final class ScrollPerformanceTests: XCTestCase {

    private func jpegData(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.jpegData(withCompressionQuality: 0.9) { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private func pixelSize(_ image: UIImage) -> (Int, Int) {
        (image.cgImage?.width ?? 0, image.cgImage?.height ?? 0)
    }

    // MARK: - Thumbnails

    func testLargeArtworkIsDecodedAtRowSize() throws {
        let image = try XCTUnwrap(ArtworkThumbnailer.thumbnail(from: jpegData(width: 2000, height: 1000), maxPixel: 200))
        let (width, height) = pixelSize(image)
        XCTAssertEqual(max(width, height), 200)
        XCTAssertEqual(width, 200)
        XCTAssertEqual(height, 100)
    }

    func testSmallArtworkIsNotEnlarged() throws {
        let image = try XCTUnwrap(ArtworkThumbnailer.thumbnail(from: jpegData(width: 100, height: 50), maxPixel: 200))
        let (width, height) = pixelSize(image)
        XCTAssertEqual(width, 100)
        XCTAssertEqual(height, 50)
    }

    func testNonImageDataGivesNoThumbnail() {
        XCTAssertNil(ArtworkThumbnailer.thumbnail(from: Data("<html>not an image</html>".utf8), maxPixel: 200))
    }

    func testArtworkCacheKeepsOversizedCoversWithinItsPixelLimit() throws {
        let key = "scroll-perf-\(UUID().uuidString)"
        let cached = try XCTUnwrap(ArtworkCache.shared.image(for: key, data: jpegData(width: ArtworkCache.maxPixelSize + 800, height: 400)))
        XCTAssertEqual(pixelSize(cached).0, ArtworkCache.maxPixelSize)
        ArtworkCache.shared.reset()
    }

    // MARK: - Memory cache

    func testMemoryCacheSeparatesSizesOfTheSameLink() throws {
        let url = try XCTUnwrap(URL(string: "https://cdn.example.com/\(UUID().uuidString).jpg"))
        let small = try XCTUnwrap(ArtworkThumbnailer.thumbnail(from: jpegData(width: 300, height: 300), maxPixel: 64))
        RemoteImageCache.shared.setImage(small, for: url, maxPixel: 64)
        XCTAssertNotNil(RemoteImageCache.shared.image(for: url, maxPixel: 64))
        XCTAssertNil(RemoteImageCache.shared.image(for: url, maxPixel: 192))
    }

    // MARK: - Disk cache

    func testDiskCacheRoundTripsARowSizedThumbnail() throws {
        let url = try XCTUnwrap(URL(string: "https://cdn.example.com/\(UUID().uuidString).jpg"))
        XCTAssertNil(ArtworkDiskCache.read(url, maxPixel: 128))
        let thumbnail = try XCTUnwrap(ArtworkThumbnailer.thumbnail(from: jpegData(width: 1000, height: 1000), maxPixel: 128))
        ArtworkDiskCache.write(thumbnail, for: url, maxPixel: 128)
        let stored = try XCTUnwrap(ArtworkDiskCache.read(url, maxPixel: 128))
        let restored = try XCTUnwrap(ArtworkThumbnailer.thumbnail(from: stored, maxPixel: 128))
        XCTAssertEqual(pixelSize(restored).0, 128)
        // A different size is a different file.
        XCTAssertNil(ArtworkDiskCache.read(url, maxPixel: 256))
    }

    func testLoaderServesAStoredThumbnailWithoutTheNetwork() async throws {
        // A host that cannot resolve: success proves the picture came from the disk cache.
        let url = try XCTUnwrap(URL(string: "https://artwork-cache-test.invalid/\(UUID().uuidString).jpg"))
        let thumbnail = try XCTUnwrap(ArtworkThumbnailer.thumbnail(from: jpegData(width: 800, height: 800), maxPixel: 96))
        ArtworkDiskCache.write(thumbnail, for: url, maxPixel: 96)

        let outcome = await ArtworkThumbnailLoader.shared.load(url: url, maxPixel: 96)
        guard case .image(let image) = outcome else { return XCTFail("expected the stored thumbnail, got \(outcome)") }
        XCTAssertEqual(pixelSize(image).0, 96)
    }

    func testLoaderDoesNotMarkUnreachableLinksPermanentlyFailed() async throws {
        let url = try XCTUnwrap(URL(string: "https://artwork-cache-test.invalid/\(UUID().uuidString).jpg"))
        let outcome = await ArtworkThumbnailLoader.shared.load(url: url, maxPixel: 96)
        switch outcome {
        case .transientFailure, .cancelled: break
        default: XCTFail("a network error should be retryable, got \(outcome)")
        }
    }

    // MARK: - Change feed

    private func makeEpisodes(count: Int, in context: NSManagedObjectContext) -> [Episode] {
        (0..<count).map { index in
            let episode = Episode(context: context)
            episode.id = UUID()
            episode.title = "Episode \(index)"
            episode.guid = UUID().uuidString
            episode.enclosureURL = "https://example.com/\(index).mp3"
            episode.pubDate = Date()
            episode.dateAdded = Date()
            return episode
        }
    }

    func testChangeFeedCollectsEveryChangedObjectOnce() throws {
        let context = PersistenceController(inMemory: true).viewContext
        let episodes = makeEpisodes(count: 4, in: context)
        try context.save()
        let notification = Notification(
            name: .NSManagedObjectContextObjectsDidChange, object: context,
            userInfo: [NSUpdatedObjectsKey: Set(episodes.prefix(2)), NSInsertedObjectsKey: Set([episodes[2]])]
        )
        let change = ManagedObjectChangeFeed.change(from: notification)
        XCTAssertEqual(change.ids, Set(episodes.prefix(3).map(\.objectID)))
        XCTAssertFalse(change.invalidatedAll)
        XCTAssertTrue(change.touches([episodes[0].objectID]))
        XCTAssertTrue(change.touches([episodes[3].objectID, episodes[2].objectID]))
        XCTAssertFalse(change.touches([episodes[3].objectID]))
    }

    func testChangeFeedTreatsInvalidateAllAsTouchingEveryRow() throws {
        let context = PersistenceController(inMemory: true).viewContext
        let episode = makeEpisodes(count: 1, in: context)[0]
        try context.save()
        let notification = Notification(
            name: .NSManagedObjectContextObjectsDidChange, object: context,
            userInfo: [NSInvalidatedAllObjectsKey: [episode.objectID]]
        )
        let change = ManagedObjectChangeFeed.change(from: notification)
        XCTAssertTrue(change.invalidatedAll)
        XCTAssertTrue(change.touches([]))
    }

    func testRowSnapshotIsAffectedByItsEpisodeShowAndSyncState() throws {
        let context = PersistenceController(inMemory: true).viewContext
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.title = "Show"
        podcast.feedURL = "https://example.com/feed.xml"
        podcast.subscribed = Date()
        let episode = makeEpisodes(count: 1, in: context)[0]
        episode.podcast = podcast
        let other = makeEpisodes(count: 1, in: context)[0]
        try context.save()

        let snapshot = EpisodePresentationSnapshot.capture(episode)
        func change(_ objects: Set<NSManagedObject>) -> ManagedObjectChangeFeed.Change {
            ManagedObjectChangeFeed.change(from: Notification(
                name: .NSManagedObjectContextObjectsDidChange, object: context,
                userInfo: [NSUpdatedObjectsKey: objects]))
        }
        XCTAssertTrue(snapshot.isAffected(by: change([episode]), episodeID: episode.objectID))
        XCTAssertTrue(snapshot.isAffected(by: change([podcast]), episodeID: episode.objectID))
        XCTAssertFalse(snapshot.isAffected(by: change([other]), episodeID: episode.objectID))
    }

    func testChangeFeedPublishesContextChangesToRows() throws {
        let context = PersistenceController(inMemory: true).viewContext
        let episode = makeEpisodes(count: 1, in: context)[0]
        try context.save()

        var received: [ManagedObjectChangeFeed.Change] = []
        let subscription = ManagedObjectChangeFeed.shared.publisher.sink { received.append($0) }
        defer { subscription.cancel() }

        episode.title = "Changed"
        context.processPendingChanges()

        XCTAssertTrue(received.contains { $0.touches([episode.objectID]) })
    }
}
