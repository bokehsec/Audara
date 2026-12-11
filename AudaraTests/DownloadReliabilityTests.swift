import XCTest
import CoreData
@testable import Audara

/// Download/storage reliability fixes: error pages are not saved as audio, a failed
/// finish stays retryable, queued downloads fill every slot, clean-up protects what
/// the downloader fetched, and the loaded episode's file outlives "mark played".
@MainActor
final class DownloadReliabilityTests: XCTestCase {

    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
    }

    override func tearDown() {
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    // MARK: - 1. Response acceptance

    private let audioURL = URL(string: "https://example.com/episode.mp3")!

    private func httpResponse(status: Int, mimeType: String) -> HTTPURLResponse {
        HTTPURLResponse(
            url: audioURL,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": mimeType]
        )!
    }

    func testLargeFileLabelledHTMLIsKept() {
        XCTAssertNil(
            PodcastDownloadManager.downloadRejectionReason(
                response: httpResponse(status: 200, mimeType: "text/html"),
                downloadedBytes: 40_000_000,
                expectedLength: 40_000_000
            )
        )
    }

    func testRejection_NonSuccessStatusIsRejected() {
        for status in [301, 403, 404, 500, 503] {
            XCTAssertNotNil(
                PodcastDownloadManager.downloadRejectionReason(
                    response: httpResponse(status: status, mimeType: "audio/mpeg"),
                    downloadedBytes: 40_000_000,
                    expectedLength: 40_000_000
                ),
                "HTTP \(status) must not be saved as audio"
            )
        }
    }

    func testRejection_HTMLPageIsRejectedEvenWith200() {
        XCTAssertNotNil(
            PodcastDownloadManager.downloadRejectionReason(
                response: httpResponse(status: 200, mimeType: "text/html; charset=utf-8"),
                downloadedBytes: 3_000,
                expectedLength: 0
            )
        )
    }

    func testRejection_NormalAudioIsAccepted() {
        XCTAssertNil(
            PodcastDownloadManager.downloadRejectionReason(
                response: httpResponse(status: 200, mimeType: "audio/mpeg"),
                downloadedBytes: 40_000_000,
                expectedLength: 39_000_000
            )
        )
        XCTAssertNil(
            PodcastDownloadManager.downloadRejectionReason(
                response: httpResponse(status: 206, mimeType: "application/octet-stream"),
                downloadedBytes: 40_000_000,
                expectedLength: 0
            )
        )
    }

    func testRejection_SmallFileKeptWhenExpectedSizeUnknownOrSmall() {
        // Unknown stated size: never reject for being small.
        XCTAssertNil(
            PodcastDownloadManager.downloadRejectionReason(
                response: httpResponse(status: 200, mimeType: "audio/mpeg"),
                downloadedBytes: 5_000,
                expectedLength: 0
            )
        )
        // Feed states under 1 MB: a short clip is plausible.
        XCTAssertNil(
            PodcastDownloadManager.downloadRejectionReason(
                response: httpResponse(status: 200, mimeType: "audio/mpeg"),
                downloadedBytes: 5_000,
                expectedLength: 500_000
            )
        )
        // No response and no stated size: keep the file.
        XCTAssertNil(
            PodcastDownloadManager.downloadRejectionReason(
                response: nil,
                downloadedBytes: 5_000,
                expectedLength: 0
            )
        )
    }

    func testRejection_TinyFileRejectedWhenFeedStatesLargeEpisode() {
        XCTAssertNotNil(
            PodcastDownloadManager.downloadRejectionReason(
                response: httpResponse(status: 200, mimeType: "audio/mpeg"),
                downloadedBytes: 2_000,
                expectedLength: 50_000_000
            )
        )
    }

    // MARK: - 1 & 6. Failure state stays retryable

    private func makeDownload(retryCount: Int32 = 0) -> Download {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.title = "Episode"
        let download = Download(context: context)
        download.id = UUID()
        download.episode = episode
        download.status = "downloading"
        download.retryCount = retryCount
        download.taskIdentifier = 42
        return download
    }

    func testRetryableFailure_RequeuesWithBackoffFirst() {
        let download = makeDownload()
        let requeued = PodcastDownloadManager.applyFailureState(
            to: download,
            error: DownloadError.invalidResponse("HTTP 404"),
            isRetryable: true,
            cooldown: 6 * 60 * 60
        )
        XCTAssertTrue(requeued)
        XCTAssertEqual(download.status, "queued")
        XCTAssertEqual(download.retryCount, 1)
        XCTAssertEqual(download.taskIdentifier, 0)
    }

    func testRetryableFailure_AfterBackoffCoolsDownButIsNeverBlocked() {
        let now = Date()
        let cooldown: TimeInterval = 6 * 60 * 60
        let download = makeDownload(retryCount: 3)
        let requeued = PodcastDownloadManager.applyFailureState(
            to: download,
            error: DownloadError.fileSystemError(CocoaError(.fileWriteUnknown)),
            isRetryable: true,
            cooldown: cooldown,
            now: now
        )
        XCTAssertFalse(requeued)
        XCTAssertEqual(download.status, "failed")
        XCTAssertGreaterThanOrEqual(download.retryCount, 0, "A move failure must not set retryCount = -1")
        XCTAssertFalse(PodcastDownloadManager.isAutomaticRetryAllowed(for: download, now: now))
        XCTAssertTrue(
            PodcastDownloadManager.isAutomaticRetryAllowed(for: download, now: now.addingTimeInterval(cooldown + 1))
        )
    }

    func testNonRetryableFailure_StillBlocksAutomaticRetry() {
        let download = makeDownload()
        let requeued = PodcastDownloadManager.applyFailureState(
            to: download,
            error: URLError(.badURL),
            isRetryable: false,
            cooldown: 6 * 60 * 60
        )
        XCTAssertFalse(requeued)
        XCTAssertEqual(download.retryCount, -1)
        XCTAssertFalse(PodcastDownloadManager.isAutomaticRetryAllowed(for: download, now: .distantFuture))
    }

    // MARK: - 5. Queue fill

    func testFillDownloadSlots_StartsUpToMaxAndContinuesPastFailedStart() {
        let ids = (0..<5).map { _ in UUID() }
        var queue = ids
        var active = 0
        var attempted: [UUID] = []

        PodcastDownloadManager.fillDownloadSlots(
            maxConcurrent: 3,
            activeCount: { active },
            dequeueNext: { queue.isEmpty ? nil : queue.removeFirst() },
            start: { id in
                attempted.append(id)
                if id != ids[1] { active += 1 }  // ids[1] fails to start
            }
        )

        XCTAssertEqual(active, 3)
        XCTAssertEqual(attempted, Array(ids[0...3]))
        XCTAssertEqual(queue, [ids[4]])
    }

    func testFillDownloadSlots_DoesNothingWhenSlotsAreFull() {
        var queue = [UUID()]
        var attempted = 0
        PodcastDownloadManager.fillDownloadSlots(
            maxConcurrent: 3,
            activeCount: { 3 },
            dequeueNext: { queue.isEmpty ? nil : queue.removeFirst() },
            start: { _ in attempted += 1 }
        )
        XCTAssertEqual(attempted, 0)
        XCTAssertEqual(queue.count, 1)
    }

    // MARK: - 3. Shared protected set

    private func makePodcast() -> Podcast {
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.title = "Podcast"
        podcast.feedURL = "https://example.com/feed/\(UUID().uuidString)"
        podcast.includeInOnDeck = false
        podcast.subscribed = Date()
        return podcast
    }

    private func makeDownloadedEpisode(
        podcast: Podcast,
        title: String,
        isPlayed: Bool = false,
        currentTime: Double = 0,
        pubDate: Date = Date()
    ) -> Episode {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.title = title
        episode.guid = "guid-\(title)-\(UUID().uuidString)"
        episode.podcast = podcast
        episode.enclosureURL = "https://example.com/\(UUID().uuidString).mp3"
        episode.pubDate = pubDate
        episode.dateAdded = pubDate
        episode.isPlayed = isPlayed
        episode.isNew = !isPlayed
        episode.currentTime = currentTime
        episode.localFileURL = "Podcasts/\(UUID().uuidString).mp3"
        return episode
    }

    func testProtectedSet_IncludesOldInProgressEpisodeAndLoadedEpisode() throws {
        let podcast = makePodcast()
        let longAgo = Date().addingTimeInterval(-60 * 24 * 60 * 60)
        let oldInProgress = makeDownloadedEpisode(podcast: podcast, title: "Old in progress", currentTime: 600)
        oldInProgress.playedDate = longAgo
        let played = makeDownloadedEpisode(podcast: podcast, title: "Played", isPlayed: true)
        let loadedPlayed = makeDownloadedEpisode(podcast: podcast, title: "Loaded", isPlayed: true)
        try context.save()

        let protectedIDs = StorageService.shared.protectedReadinessEpisodeIDs(
            context: context,
            loadedEpisodeID: loadedPlayed.id
        )

        XCTAssertTrue(protectedIDs.contains(oldInProgress.objectID))
        XCTAssertTrue(protectedIDs.contains(loadedPlayed.objectID))
        XCTAssertFalse(protectedIDs.contains(played.objectID))
    }

    func testProtectedSet_IncludesCappedSyncToWatchPlaylistEpisodes() throws {
        let originalLimit = UserDefaults.standard.string(forKey: AppPreferenceKey.watchPlaylistSyncLimit)
        AppPreferences.setWatchPlaylistSyncLimit(.tenUnplayed)
        addTeardownBlock {
            if let originalLimit {
                UserDefaults.standard.set(originalLimit, forKey: AppPreferenceKey.watchPlaylistSyncLimit)
            } else {
                UserDefaults.standard.removeObject(forKey: AppPreferenceKey.watchPlaylistSyncLimit)
            }
        }

        let podcast = makePodcast()
        let playlist = Playlist(context: context)
        playlist.id = UUID()
        playlist.title = "Watch"
        playlist.createdAt = Date()
        playlist.updatedAt = Date()
        playlist.kind = PlaylistKind.manual.rawValue
        playlist.syncToWatch = true

        var episodes: [Episode] = []
        for index in 0..<12 {
            let episode = makeDownloadedEpisode(podcast: podcast, title: "Playlist \(index)")
            let item = PlaylistItem(context: context)
            item.id = UUID()
            item.addedAt = Date()
            item.sortOrder = Int32(index)
            item.playlist = playlist
            item.episode = episode
            episodes.append(episode)
        }
        try context.save()

        // The downloader and clean-up use the same capped list.
        let readiness = StorageService.shared.watchSyncPlaylistReadinessEpisodes(in: context)
        XCTAssertEqual(readiness.map(\.objectID), episodes.prefix(10).map(\.objectID))

        let protectedIDs = StorageService.shared.protectedReadinessEpisodeIDs(context: context)
        for episode in episodes.prefix(10) {
            XCTAssertTrue(protectedIDs.contains(episode.objectID), "\(episode.title ?? "") should be protected")
        }
        for episode in episodes.suffix(2) {
            XCTAssertFalse(protectedIDs.contains(episode.objectID), "\(episode.title ?? "") is beyond the cap")
        }
    }

    // MARK: - 2. Loaded episode's file outlives mark-played

    func testDeferredPlayedFile_KeptWhileLoadedThenDeletedWhenUnloaded() throws {
        let podcast = makePodcast()
        let episode = makeDownloadedEpisode(podcast: podcast, title: "Finished", isPlayed: true)
        try context.save()

        XCTAssertFalse(
            PodcastDownloadManager.shouldDeleteDeferredPlayedFile(
                episode,
                loadedEpisodeID: episode.id,
                protectedEpisodeIDs: []
            ),
            "Still loaded in the player"
        )
        XCTAssertTrue(
            PodcastDownloadManager.shouldDeleteDeferredPlayedFile(
                episode,
                loadedEpisodeID: UUID(),
                protectedEpisodeIDs: []
            ),
            "Another item is loaded"
        )
        XCTAssertTrue(
            PodcastDownloadManager.shouldDeleteDeferredPlayedFile(
                episode,
                loadedEpisodeID: nil,
                protectedEpisodeIDs: []
            ),
            "Nothing is loaded"
        )
    }

    func testDeferredPlayedFile_NotDeletedIfUnplayedAgainOrProtected() throws {
        let podcast = makePodcast()
        let episode = makeDownloadedEpisode(podcast: podcast, title: "Restarted", isPlayed: true)
        try context.save()

        XCTAssertFalse(
            PodcastDownloadManager.shouldDeleteDeferredPlayedFile(
                episode,
                loadedEpisodeID: nil,
                protectedEpisodeIDs: [episode.objectID]
            )
        )

        episode.isPlayed = false
        XCTAssertFalse(
            PodcastDownloadManager.shouldDeleteDeferredPlayedFile(
                episode,
                loadedEpisodeID: nil,
                protectedEpisodeIDs: []
            )
        )
    }
}
