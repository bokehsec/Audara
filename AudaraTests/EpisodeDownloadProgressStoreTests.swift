import XCTest
import Observation
@testable import Audara

@MainActor
final class EpisodeDownloadProgressStoreTests: XCTestCase {

    private func progress(_ id: UUID, _ value: Double) -> DownloadProgress {
        DownloadProgress(episodeId: id, progress: value, bytesDownloaded: Int64(value * 100), bytesTotal: 100)
    }

    func testApplyPublishesAndClearsEntries() {
        let store = EpisodeDownloadProgressStore()
        let id = UUID()
        let started = [id: progress(id, 0)]

        store.apply(old: [:], new: started)
        XCTAssertEqual(store[id], progress(id, 0))

        store.apply(old: started, new: [:])
        XCTAssertNil(store[id])
        XCTAssertNil(store.progress(for: nil))
    }

    func testObserverIsOnlyInvalidatedByItsOwnEpisode() {
        let store = EpisodeDownloadProgressStore()
        let watched = UUID()
        let other = UUID()
        var invalidations = 0

        withObservationTracking {
            _ = store[watched]
        } onChange: {
            invalidations += 1
        }

        store.apply(old: [:], new: [other: progress(other, 0.5)])
        XCTAssertEqual(invalidations, 0)

        store.apply(old: [:], new: [watched: progress(watched, 0.25)])
        XCTAssertEqual(invalidations, 1)
    }
}
