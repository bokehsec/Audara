import XCTest
import CoreData
@testable import Audara

@MainActor
final class EpisodeDownloadDisplayStateTests: XCTestCase {

    private func live(_ id: UUID, progress: Double, bytes: Int64) -> DownloadProgress {
        DownloadProgress(episodeId: id, progress: progress, bytesDownloaded: bytes, bytesTotal: 100_000_000)
    }

    // MARK: Saved state

    func testPersistedStateFromDownloadRow() {
        func resolve(_ status: String?, error: String? = nil, source: String? = "manual", downloaded: Bool = false) -> EpisodeDownloadPersistedState {
            .resolve(isDownloaded: downloaded, status: status, lastError: error, downloadSource: source)
        }
        XCTAssertEqual(resolve("failed", error: "x", downloaded: true), .downloaded)
        XCTAssertEqual(resolve(nil), .none)
        XCTAssertEqual(resolve("cancelled"), .none)
        XCTAssertEqual(resolve("queued"), .inProgress(lastError: nil))
        XCTAssertEqual(resolve("queued", error: "The Internet connection appears to be offline."),
                       .inProgress(lastError: "The Internet connection appears to be offline."))
        XCTAssertEqual(resolve("downloading"), .inProgress(lastError: nil))
        XCTAssertEqual(resolve("failed", error: "Server did not return audio (HTTP 403)"),
                       .failed(reason: "Server did not return audio (HTTP 403)"))
        XCTAssertEqual(resolve("failed", error: "   "), .failed(reason: nil))
    }

    @MainActor
    func testRowsFlagOnlyDownloadsTheListenerAskedFor() {
        let id = UUID()
        XCTAssertFalse(EpisodeDownloadIssueStore.shared.wasRequested(id))
        EpisodeDownloadIssueStore.shared.markRequested(id)
        XCTAssertTrue(EpisodeDownloadIssueStore.shared.wasRequested(id))
    }

    func testBareSystemErrorGetsAReadableReason() {
        XCTAssertEqual(EpisodeDownloadPersistedState.friendlyReason("unknown error"), "Service unavailable")
        XCTAssertEqual(EpisodeDownloadPersistedState.friendlyReason(" Unknown Error "), "Service unavailable")
        XCTAssertEqual(EpisodeDownloadPersistedState.friendlyReason("HTTP 403"), "HTTP 403")
        XCTAssertNil(EpisodeDownloadPersistedState.friendlyReason(nil))
    }

    func testDeferredAutomaticDownloadIsNotShownAsFailure() {
        let cap = "Podcast storage cap reached"
        XCTAssertEqual(EpisodeDownloadPersistedState.resolve(isDownloaded: false, status: "failed", lastError: cap, downloadSource: "auto-cache"), .none)
        XCTAssertEqual(EpisodeDownloadPersistedState.resolve(isDownloaded: false, status: "failed", lastError: cap, downloadSource: "manual"), .failed(reason: cap))
    }

    // MARK: Display state and wording

    func testStartingUntilBytesArrive() {
        let id = UUID()
        let state = EpisodeDownloadDisplayState.resolve(persisted: .inProgress(lastError: nil), live: live(id, progress: 0, bytes: 0), issue: nil)
        XCTAssertEqual(state, .starting(retryingAfter: nil))
        XCTAssertEqual(state.statusText, "Starting…")
        XCTAssertTrue(state.isActive)
    }

    func testDownloadingShowsPercentAndNormalByteCount() {
        let id = UUID()
        let state = EpisodeDownloadDisplayState.resolve(persisted: .inProgress(lastError: nil), live: live(id, progress: 0.42, bytes: 12_300_000), issue: nil)
        guard case .downloading(let fraction, let bytes) = state else { return XCTFail("expected downloading, got \(state)") }
        XCTAssertEqual(fraction, 0.42, accuracy: 0.0001)
        XCTAssertEqual(bytes, 12_300_000)
        let text = state.statusText ?? ""
        XCTAssertTrue(text.hasPrefix("Downloading… 42%"), text)
        XCTAssertFalse(text.localizedCaseInsensitiveContains("zero"), text)
    }

    func testNeverShowsZeroKB() {
        XCTAssertNil(EpisodeDownloadDisplayState.byteCountText(0))
        XCTAssertNil(EpisodeDownloadDisplayState.byteCountText(-5))
        XCTAssertNotNil(EpisodeDownloadDisplayState.byteCountText(2_048))
        let zeroBytes = EpisodeDownloadDisplayState.downloading(fraction: 0.05, bytes: 0)
        XCTAssertEqual(zeroBytes.statusText, "Downloading… 5%")
    }

    func testRetryWaitingAfterAFailedAttempt() {
        let state = EpisodeDownloadDisplayState.resolve(persisted: .inProgress(lastError: "timed out"), live: nil, issue: nil)
        XCTAssertEqual(state, .starting(retryingAfter: "timed out"))
        XCTAssertEqual(state.statusText, "Retrying…")
    }

    func testFailureKeepsItsReason() {
        let state = EpisodeDownloadDisplayState.resolve(persisted: .failed(reason: "HTTP 403"), live: nil, issue: nil)
        XCTAssertEqual(state, .failed(reason: "HTTP 403"))
        XCTAssertEqual(state.statusText, "Download failed")
        XCTAssertFalse(state.isActive)
    }

    func testRefusedStartShowsAsFailureEvenWithoutASavedRow() {
        let state = EpisodeDownloadDisplayState.resolve(persisted: .none, live: nil, issue: "Not enough storage. Need 80MB, have 10MB")
        XCTAssertEqual(state, .failed(reason: "Not enough storage. Need 80MB, have 10MB"))
    }

    func testDownloadedWinsOverEverythingElse() {
        let id = UUID()
        XCTAssertEqual(EpisodeDownloadDisplayState.resolve(persisted: .downloaded, live: live(id, progress: 0.5, bytes: 1), issue: "x"), .downloaded)
    }

    func testNothingToShowForAnEpisodeThatOnlyStreams() {
        let state = EpisodeDownloadDisplayState.resolve(persisted: .none, live: nil, issue: nil)
        XCTAssertEqual(state, .none)
        XCTAssertNil(state.statusText)
    }

    // MARK: Issue store

    func testIssueStoreIsPerEpisode() {
        let store = EpisodeDownloadIssueStore()
        let a = UUID(), b = UUID()
        store.set("no space", for: a)
        XCTAssertEqual(store[a], "no space")
        XCTAssertNil(store[b])
        store.set(nil, for: a)
        XCTAssertNil(store[a])
    }

    // MARK: Row refresh

    /// A download row captured before its first save has a temporary id; later changes carry the
    /// permanent id, so the snapshot must keep listening until it is re-captured.
    func testSnapshotFollowsAChangeWhileItsDownloadRowHasATemporaryID() throws {
        let context = PersistenceController(inMemory: true).container.viewContext
        let episode = Episode(context: context)
        episode.id = UUID()
        let download = Download(context: context)
        download.id = UUID()
        download.episode = episode
        XCTAssertTrue(download.objectID.isTemporaryID)

        var snapshot = EpisodePresentationSnapshot()
        snapshot.downloadObjectID = download.objectID
        let unrelated = ManagedObjectChangeFeed.Change(ids: [], invalidatedAll: false)
        XCTAssertTrue(snapshot.isAffected(by: unrelated, episodeID: episode.objectID))

        try context.obtainPermanentIDs(for: [download])
        snapshot.downloadObjectID = download.objectID
        XCTAssertFalse(download.objectID.isTemporaryID)
        XCTAssertFalse(snapshot.isAffected(by: unrelated, episodeID: episode.objectID))
        XCTAssertTrue(snapshot.isAffected(by: .init(ids: [download.objectID], invalidatedAll: false), episodeID: episode.objectID))
    }
}
