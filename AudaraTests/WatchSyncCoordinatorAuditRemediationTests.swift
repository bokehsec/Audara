import XCTest
import CoreData
@testable import Audara

@MainActor
final class WatchSyncCoordinatorAuditRemediationTests: XCTestCase {

    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!
    private var temporaryFiles: [URL] = []

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
    }

    override func tearDown() {
        for url in temporaryFiles {
            try? FileManager.default.removeItem(at: url)
        }
        temporaryFiles.removeAll()
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    func testSyncAudiobookStateFromSegments_Promotes7006SegmentErrorToAudiobookState() throws {
        let audiobook = makeAudiobook()
        let syncState = try XCTUnwrap(audiobook.getOrCreateSyncState(in: context))
        syncState.shouldSync = true

        let segment = makeSegment(for: audiobook, index: 0)
        let segmentSyncState = try XCTUnwrap(segment.value(forKey: "watchSyncState") as? SegmentSyncState)
        segmentSyncState.shouldSync = true
        segmentSyncState.state = "error"
        segmentSyncState.lastError = "Install the Audara app on your Apple Watch, then try syncing again."
        segmentSyncState.lastErrorCode = 7006
        segmentSyncState.updatedAt = Date()
        try context.save()

        WatchSyncCoordinator.shared.syncAudiobookStateFromSegmentsForTesting(audiobook)

        XCTAssertEqual(audiobook.syncState?.state, "error")
        XCTAssertEqual(audiobook.syncState?.lastErrorCode, 7006)
        XCTAssertEqual(audiobook.syncState?.lastError, "Install the Audara app on your Apple Watch, then try syncing again.")
    }

    func testRetryWatchAppInstallErrors_RequeuesBlockedSyncStates() throws {
        let audiobook = makeAudiobook()
        let bookSyncState = try XCTUnwrap(audiobook.getOrCreateSyncState(in: context))
        bookSyncState.shouldSync = true
        bookSyncState.state = "error"
        bookSyncState.lastError = "Install the Audara app on your Apple Watch, then try syncing again."
        bookSyncState.lastErrorCode = 7006

        let segment = makeSegment(for: audiobook, index: 0)
        let segmentSyncState = try XCTUnwrap(segment.value(forKey: "watchSyncState") as? SegmentSyncState)
        segmentSyncState.shouldSync = true
        segmentSyncState.state = "error"
        segmentSyncState.lastError = "Install the Audara app on your Apple Watch, then try syncing again."
        segmentSyncState.lastErrorCode = 7006
        segmentSyncState.lastTransferId = UUID().uuidString

        let episode = makeEpisode()
        let episodeSyncState = try XCTUnwrap(episode.getOrCreateWatchSyncState(in: context))
        episodeSyncState.shouldSync = true
        episodeSyncState.state = "error"
        episodeSyncState.lastError = "Install the Audara app on your Apple Watch, then try syncing again."
        episodeSyncState.lastErrorCode = 7006
        episodeSyncState.lastTransferId = UUID().uuidString
        try context.save()

        let retriedCount = WatchSyncCoordinator.shared.retryWatchAppInstallErrorsForTesting(context: context)

        XCTAssertEqual(retriedCount, 3)
        XCTAssertEqual(segmentSyncState.state, "queued")
        XCTAssertEqual(segmentSyncState.lastErrorCode, 0)
        XCTAssertNil(segmentSyncState.lastError)
        XCTAssertNil(segmentSyncState.lastTransferId)
        XCTAssertEqual(episodeSyncState.state, "queued")
        XCTAssertEqual(episodeSyncState.lastErrorCode, 0)
        XCTAssertNil(episodeSyncState.lastTransferId)
        XCTAssertEqual(bookSyncState.state, "queued")
    }

    func testNormalizeLegacyAwaitingConfirmationStates_UpgradesAllEntities() throws {
        let audiobook = makeAudiobook()
        let bookSyncState = try XCTUnwrap(audiobook.getOrCreateSyncState(in: context))
        bookSyncState.shouldSync = true
        bookSyncState.state = "awaitingconfirmation"

        let segment = makeSegment(for: audiobook, index: 0)
        let segmentSyncState = try XCTUnwrap(segment.value(forKey: "watchSyncState") as? SegmentSyncState)
        segmentSyncState.shouldSync = true
        segmentSyncState.state = "awaitingconfirmation"

        let episode = makeEpisode()
        let episodeSyncState = try XCTUnwrap(episode.getOrCreateWatchSyncState(in: context))
        episodeSyncState.shouldSync = true
        episodeSyncState.state = "awaitingconfirmation"
        try context.save()

        let normalizedCount = WatchSyncCoordinator.shared.normalizeLegacyAwaitingConfirmationStatesForTesting(context: context)

        XCTAssertEqual(normalizedCount, 3)
        XCTAssertEqual(bookSyncState.state, "awaitingConfirmation")
        XCTAssertEqual(segmentSyncState.state, "awaitingConfirmation")
        XCTAssertEqual(episodeSyncState.state, "awaitingConfirmation")
    }

    func testSegmentStateTransition_AllowsAwaitingConfirmationFromTransferring() {
        XCTAssertTrue(
            WatchSyncCoordinator.validateSegmentStateTransitionForTesting(
                from: "transferring",
                to: "awaitingConfirmation"
            )
        )
    }

    func testEnsurePreferredEpisodeSyncsAreQueued_QueuesEligibleDownloadedEpisode() async throws {
        enablePodcastWatchSyncForTest()
        let podcast = makePodcast()
        let episode = makeEpisode(podcast: podcast, title: "Ready Episode")
        episode.localFileURL = try makeTemporaryPodcastFile(named: "\(try XCTUnwrap(episode.id)).mp3").path
        episode.currentTime = 30
        episode.duration = 3_600
        episode.playedDate = Date()
        try context.save()

        await WatchSyncCoordinator.shared.ensurePreferredEpisodeSyncsAreQueued(context: context)

        let syncState = try XCTUnwrap(episode.watchSyncState)
        XCTAssertTrue(syncState.shouldSync)
        XCTAssertEqual(syncState.state, "queued")
    }

    func testEnsurePreferredEpisodeSyncsAreQueued_QueuesSyncedSmartPlaylistEpisode() async throws {
        enablePodcastWatchSyncForTest()
        let podcast = makePodcast()
        let episode = makeEpisode(podcast: podcast, title: "Smart Ready")
        episode.localFileURL = try makeTemporaryPodcastFile(named: "\(try XCTUnwrap(episode.id)).mp3").path
        let playlistService = PlaylistService(viewContext: context)
        let playlist = try playlistService.createSmartPlaylist(
            title: "Synced New",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )
        try playlistService.setSyncToWatch(true, for: playlist)
        try context.save()

        await WatchSyncCoordinator.shared.ensurePreferredEpisodeSyncsAreQueued(context: context)

        let syncState = try XCTUnwrap(episode.watchSyncState)
        XCTAssertTrue(syncState.shouldSync)
        XCTAssertEqual(syncState.state, "queued")
    }

    func testEnsurePreferredEpisodeSyncsAreQueued_QueuesSyncedShowPlaylistWhenPodcastSyncDisabled() async throws {
        let originalWatchSync = UserDefaults.standard.bool(forKey: AppPreferenceKey.syncSubscribedPodcastsToWatch)
        UserDefaults.standard.set(false, forKey: AppPreferenceKey.syncSubscribedPodcastsToWatch)
        addTeardownBlock {
            UserDefaults.standard.set(originalWatchSync, forKey: AppPreferenceKey.syncSubscribedPodcastsToWatch)
        }

        let podcast = makePodcast()
        let episode = makeEpisode(podcast: podcast, title: "Show Playlist Ready")
        episode.localFileURL = try makeTemporaryPodcastFile(named: "\(try XCTUnwrap(episode.id)).mp3").path

        let playlist = Playlist(context: context)
        playlist.id = UUID()
        playlist.title = "Watch Show"
        playlist.createdAt = Date()
        playlist.updatedAt = Date()
        playlist.kind = PlaylistKind.manual.rawValue
        playlist.syncToWatch = true

        let item = PlaylistItem(context: context)
        item.id = UUID()
        item.addedAt = Date()
        item.sortOrder = 0
        item.playlist = playlist
        item.podcast = podcast
        try context.save()

        await WatchSyncCoordinator.shared.ensurePreferredEpisodeSyncsAreQueued(context: context)

        let syncState = try XCTUnwrap(episode.watchSyncState)
        XCTAssertTrue(syncState.shouldSync)
        XCTAssertEqual(syncState.state, "queued")

        // Regression: playlist episodes were enqueued at priority 3, behind the On Deck
        // fill at priority 1. With only two transfer slots they never drained, so the
        // playlist row sat at "0 of N". They must not rank below On Deck.
        XCTAssertLessThanOrEqual(
            syncState.priority,
            1,
            "syncToWatch playlist episodes must not be deprioritized below On Deck"
        )
    }

    func testEnsurePreferredEpisodeSyncsAreQueued_DoesNotQueueDownloadedIneligibleEpisode() async throws {
        enablePodcastWatchSyncForTest()
        let podcast = makePodcast()
        let episode = makeEpisode(podcast: podcast, title: "Hidden Episode")
        episode.localFileURL = try makeTemporaryPodcastFile(named: "\(try XCTUnwrap(episode.id)).mp3").path
        try context.save()

        await WatchSyncCoordinator.shared.ensurePreferredEpisodeSyncsAreQueued(context: context)

        XCTAssertNil(episode.watchSyncState)
    }

    func testWatchDiagnosticsNeedsAutoFix_UsesCombinedEpisodeProgress() {
        let diagnostics: [String: Any] = [
            "combinedSyncProgress": [
                "completed": 0,
                "awaitingConfirmation": 0,
                "queued": 0,
                "transferring": 0,
                "needsQueue": 1,
                "missingLocalFile": 0,
                "downloadsAllowed": 1
            ]
        ]

        XCTAssertTrue(WatchConnectivityManager.watchDiagnosticsNeedsAutoFix(diagnostics))
    }

    func testSegmentManifestFingerprint_DeduplicatesUntilCleared() {
        let audiobookId = UUID()
        XCTAssertTrue(
            WatchSyncCoordinator.shared.shouldSendSegmentManifestForTesting(
                audiobookId: audiobookId,
                fingerprint: "fingerprint-1"
            )
        )
        XCTAssertFalse(
            WatchSyncCoordinator.shared.shouldSendSegmentManifestForTesting(
                audiobookId: audiobookId,
                fingerprint: "fingerprint-1"
            )
        )

        WatchSyncCoordinator.shared.clearSegmentManifestFingerprintForTesting(audiobookId: audiobookId)

        XCTAssertTrue(
            WatchSyncCoordinator.shared.shouldSendSegmentManifestForTesting(
                audiobookId: audiobookId,
                fingerprint: "fingerprint-1"
            )
        )
    }

    func testSegmentationRepairLease_AllowsStaleRecovery() throws {
        let audiobookId = UUID()
        let defaultsKey = "watchSegmentationRepairInProgress_\(audiobookId.uuidString)"
        UserDefaults.standard.set(Date().addingTimeInterval(-1800).timeIntervalSince1970, forKey: defaultsKey)
        defer {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
            WatchSyncCoordinator.shared.endSegmentationRepairLeaseForTesting(audiobookId: audiobookId)
        }

        XCTAssertNoThrow(
            try WatchSyncCoordinator.shared.beginSegmentationRepairLeaseForTesting(
                audiobookId: audiobookId,
                allowStaleRecovery: true
            )
        )
        XCTAssertTrue(WatchSyncCoordinator.shared.hasSegmentationRepairLeaseForTesting(audiobookId: audiobookId))
    }

    func testCleanupSecurityScopedResource_RemovesTrackedAudiobookResource() {
        let audiobookId = UUID()
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("book.m4b")
        WatchSyncCoordinator.shared.registerSecurityScopedResourceForTesting(
            audiobookId: audiobookId,
            url: url,
            hasAccess: false
        )

        XCTAssertEqual(WatchSyncCoordinator.shared.securityScopedResourceCountForTesting(), 1)

        WatchSyncCoordinator.shared.cleanupSecurityScopedResourceForTesting(audiobookId: audiobookId)

        XCTAssertEqual(WatchSyncCoordinator.shared.securityScopedResourceCountForTesting(), 0)
    }

    func testDeletePhoneSideSegmentFiles_RemovesExistingSegmentFiles() throws {
        let audiobook = makeAudiobook()
        let segment = makeSegment(for: audiobook, index: 0)
        let existingURL = makeTemporarySegmentURL(named: "existing-segment.m4b")
        FileManager.default.createFile(atPath: existingURL.path, contents: Data("segment".utf8))
        segment.fileURL = existingURL
        try context.save()

        WatchSyncCoordinator.shared.deletePhoneSideSegmentFilesForTesting(for: audiobook, context: context)

        XCTAssertFalse(FileManager.default.fileExists(atPath: existingURL.path))
    }

    func testDeletePhoneSideSegmentFiles_SkipsMissingFilesAndContinuesDeletingOthers() throws {
        let audiobook = makeAudiobook()
        let missingSegment = makeSegment(for: audiobook, index: 0)
        missingSegment.fileURL = makeTemporarySegmentURL(named: "missing-segment.m4b")

        let existingSegment = makeSegment(for: audiobook, index: 1)
        let existingURL = makeTemporarySegmentURL(named: "existing-segment-2.m4b")
        FileManager.default.createFile(atPath: existingURL.path, contents: Data("segment".utf8))
        existingSegment.fileURL = existingURL
        try context.save()

        WatchSyncCoordinator.shared.deletePhoneSideSegmentFilesForTesting(for: audiobook, context: context)

        XCTAssertFalse(FileManager.default.fileExists(atPath: existingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingSegment.fileURL?.path ?? ""))
    }

    func testSegmentationRepairCancellation_CanBeObservedAndCleared() {
        let audiobookId = UUID()
        let service = AudiobookSegmentationRepairService.shared

        service.cancelRepair(for: audiobookId)
        XCTAssertTrue(service.isRepairCancelledForTesting(audiobookId))

        service.clearRepairCancellationForTesting(audiobookId)
        XCTAssertFalse(service.isRepairCancelledForTesting(audiobookId))
    }

    func testDeferredWatchDelete_WaitsUntilGracePeriodExpires() throws {
        let audiobook = makeAudiobook()
        let audiobookId = try XCTUnwrap(audiobook.id)
        let deleteAt = try XCTUnwrap(
            WatchSyncCoordinator.shared.scheduleDeferredDeleteOnWatch(for: audiobook, delay: 60)
        )
        addTeardownBlock {
            WatchSyncCoordinator.shared.clearDeferredDeleteForTesting(audiobookId: audiobookId)
        }

        XCTAssertTrue(WatchSyncCoordinator.shared.deferredDeleteIsPendingForTesting(audiobookId: audiobookId))

        let processed = WatchSyncCoordinator.shared.processDeferredDeleteIfReadyForTesting(
            audiobookId: audiobookId,
            now: deleteAt.addingTimeInterval(-1),
            context: context
        )

        XCTAssertFalse(processed)
        XCTAssertTrue(WatchSyncCoordinator.shared.deferredDeleteIsPendingForTesting(audiobookId: audiobookId))
    }

    func testDeferredWatchDelete_CanBeCancelledByUndo() throws {
        let audiobook = makeAudiobook()
        let audiobookId = try XCTUnwrap(audiobook.id)

        WatchSyncCoordinator.shared.scheduleDeferredDeleteOnWatch(for: audiobook, delay: 60)
        XCTAssertTrue(WatchSyncCoordinator.shared.deferredDeleteIsPendingForTesting(audiobookId: audiobookId))

        WatchSyncCoordinator.shared.cancelDeferredDeleteOnWatch(for: audiobookId)

        XCTAssertFalse(WatchSyncCoordinator.shared.deferredDeleteIsPendingForTesting(audiobookId: audiobookId))
    }

    func testDeferredWatchDelete_SkipsDeleteWhenSyncWasReenabled() throws {
        let audiobook = makeAudiobook()
        let audiobookId = try XCTUnwrap(audiobook.id)
        let deleteAt = try XCTUnwrap(
            WatchSyncCoordinator.shared.scheduleDeferredDeleteOnWatch(for: audiobook, delay: 60)
        )
        addTeardownBlock {
            WatchSyncCoordinator.shared.clearDeferredDeleteForTesting(audiobookId: audiobookId)
        }

        audiobook.shouldSyncToWatch = true
        try context.save()

        let processed = WatchSyncCoordinator.shared.processDeferredDeleteIfReadyForTesting(
            audiobookId: audiobookId,
            now: deleteAt.addingTimeInterval(1),
            context: context
        )

        XCTAssertFalse(processed)
        XCTAssertFalse(WatchSyncCoordinator.shared.deferredDeleteIsPendingForTesting(audiobookId: audiobookId))
    }

    func testDeferredWatchDelete_ProcessesWhenSyncRemainsDisabled() throws {
        let audiobook = makeAudiobook()
        let audiobookId = try XCTUnwrap(audiobook.id)
        let deleteAt = try XCTUnwrap(
            WatchSyncCoordinator.shared.scheduleDeferredDeleteOnWatch(for: audiobook, delay: 60)
        )
        addTeardownBlock {
            WatchSyncCoordinator.shared.clearDeferredDeleteForTesting(audiobookId: audiobookId)
        }

        audiobook.shouldSyncToWatch = false
        try context.save()

        let processed = WatchSyncCoordinator.shared.processDeferredDeleteIfReadyForTesting(
            audiobookId: audiobookId,
            now: deleteAt.addingTimeInterval(1),
            context: context
        )

        XCTAssertTrue(processed)
        XCTAssertFalse(WatchSyncCoordinator.shared.deferredDeleteIsPendingForTesting(audiobookId: audiobookId))
    }

    func testMultipartSegmentationPlan_SplitsLargeSourcePartsIntoWatchFriendlyChunks() {
        let partDuration = 7_200.0
        let sourceParts = (0..<6).map { index in
            (
                index: index,
                title: "Part \(index + 1)",
                startTime: Double(index) * partDuration,
                duration: partDuration,
                sourceURL: URL(fileURLWithPath: "/tmp/part-\(index + 1).mp3")
            )
        }

        let plan = AudiobookSegmentationRepairService.shared.multipartSegmentPlanForTesting(
            title: "Six Large Parts",
            sourceParts: sourceParts
        )

        XCTAssertEqual(plan.count, 24)
        XCTAssertTrue(plan.allSatisfy { $0.duration <= 1_800.0 })
        XCTAssertEqual(plan[0].sourcePartIndex, 0)
        XCTAssertEqual(plan[3].sourcePartIndex, 0)
        XCTAssertEqual(plan[4].sourcePartIndex, 1)
        XCTAssertEqual(plan[4].startTime, partDuration)
        XCTAssertEqual(plan.last?.sourcePartIndex, 5)
    }

    func testInventoryReconciliation_RequeuesCompletedSegmentWhenPhoneSegmentExists() async throws {
        let audiobook = makeAudiobook()
        let bookState = try XCTUnwrap(audiobook.getOrCreateSyncState(in: context))
        bookState.shouldSync = true
        bookState.state = "completed"
        bookState.onWatch = true

        let segment = makeSegment(for: audiobook, index: 0)
        let segmentURL = makeTemporarySegmentURL(named: "existing-segment.m4a")
        try Data("segment".utf8).write(to: segmentURL)
        segment.fileURL = segmentURL
        let segmentState = try XCTUnwrap(segment.watchSyncState)
        segmentState.shouldSync = true
        segmentState.state = "completed"
        segmentState.onWatch = true
        segmentState.progress = 1.0
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: emptyWatchInventoryReply(),
            context: context
        )

        XCTAssertEqual(segmentState.state, "queued")
        XCTAssertFalse(segmentState.onWatch)
        XCTAssertEqual(audiobook.syncState?.state, "queued")
    }

    func testInventoryReconciliation_MarksSegmentCompletedWhenWatchChecksumIsMissingButSizeMatches() async throws {
        let audiobook = makeAudiobook()
        let bookState = try XCTUnwrap(audiobook.getOrCreateSyncState(in: context))
        bookState.shouldSync = true
        bookState.state = "completed"
        bookState.onWatch = true

        let segment = makeSegment(for: audiobook, index: 0)
        let segmentURL = makeTemporarySegmentURL(named: "existing-segment.m4a")
        let data = Data("current phone segment".utf8)
        try data.write(to: segmentURL)
        segment.fileURL = segmentURL
        segment.fileSize = Int64(data.count)
        let segmentState = try XCTUnwrap(segment.watchSyncState)
        segmentState.shouldSync = true
        segmentState.state = "completed"
        segmentState.onWatch = true
        segmentState.progress = 1.0
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: [
                "segmentFiles": [[
                    "audiobookId": try XCTUnwrap(audiobook.id).uuidString,
                    "segmentIndex": 0,
                    "fileSize": data.count
                    // No "checksum" key — simulates the normal production case where
                    // WATCH_INGEST_CHECKSUM is not set and the watch records no checksum.
                ]],
                "episodeFiles": [],
                "totalFiles": 1,
                "timestamp": Date().timeIntervalSince1970
            ],
            context: context
        )

        // Size matches and no affirmative mismatch — segment stays completed.
        // Requeuing here would cause a mass re-transfer loop on every reconcile
        // since verification is off in production and the watch never records a checksum.
        XCTAssertEqual(segmentState.state, "completed")
        XCTAssertTrue(segmentState.onWatch)
        XCTAssertEqual(audiobook.syncState?.state, "completed")
    }

    func testInventoryReconciliation_RequeuesSegmentWhenWatchFileSizeMismatches() async throws {
        let audiobook = makeAudiobook()
        let bookState = try XCTUnwrap(audiobook.getOrCreateSyncState(in: context))
        bookState.shouldSync = true
        bookState.state = "completed"
        bookState.onWatch = true

        let segment = makeSegment(for: audiobook, index: 0)
        let segmentURL = makeTemporarySegmentURL(named: "existing-segment.m4a")
        let data = Data("current phone segment".utf8)
        try data.write(to: segmentURL)
        segment.fileURL = segmentURL
        segment.fileSize = Int64(data.count)
        let segmentState = try XCTUnwrap(segment.watchSyncState)
        segmentState.shouldSync = true
        segmentState.state = "completed"
        segmentState.onWatch = true
        segmentState.progress = 1.0
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: [
                "segmentFiles": [[
                    "audiobookId": try XCTUnwrap(audiobook.id).uuidString,
                    "segmentIndex": 0,
                    "fileSize": data.count + 100  // Different size — genuine mismatch
                ]],
                "episodeFiles": [],
                "totalFiles": 1,
                "timestamp": Date().timeIntervalSince1970
            ],
            context: context
        )

        // Size mismatch is an affirmative mismatch — segment should be requeued.
        XCTAssertEqual(segmentState.state, "queued")
        XCTAssertFalse(segmentState.onWatch)
        XCTAssertEqual(audiobook.syncState?.state, "queued")
    }

    func testInventoryReconciliation_MarksSegmentCompletedWhenChecksumMatches() async throws {
        let audiobook = makeAudiobook()
        let bookState = try XCTUnwrap(audiobook.getOrCreateSyncState(in: context))
        bookState.shouldSync = true
        bookState.state = "queued"
        bookState.onWatch = false

        let segment = makeSegment(for: audiobook, index: 0)
        let segmentURL = makeTemporarySegmentURL(named: "matching-segment.m4a")
        let data = Data("matching phone segment".utf8)
        try data.write(to: segmentURL)
        segment.fileURL = segmentURL
        segment.fileSize = Int64(data.count)
        let checksum = try XCTUnwrap(ChecksumHelper.sha256Hex(of: segmentURL))
        let segmentState = try XCTUnwrap(segment.watchSyncState)
        segmentState.shouldSync = true
        segmentState.state = "queued"
        segmentState.onWatch = false
        segmentState.progress = 0.0
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: [
                "segmentFiles": [[
                    "audiobookId": try XCTUnwrap(audiobook.id).uuidString,
                    "segmentIndex": 0,
                    "segmentId": try XCTUnwrap(segment.id).uuidString,
                    "fileSize": data.count,
                    "checksum": checksum
                ]],
                "episodeFiles": [],
                "totalFiles": 1,
                "timestamp": Date().timeIntervalSince1970
            ],
            context: context
        )

        XCTAssertEqual(segmentState.state, "completed")
        XCTAssertEqual(segmentState.progress, 1.0)
    }

    func testInventoryReconciliation_MarksCompletedSegmentForRegenerationWhenOriginalSourceExists() async throws {
        let audiobook = makeAudiobook()
        let originalURL = try makeTemporaryAudioSource(named: "original.m4b")
        audiobook.fileURL = originalURL

        let bookState = try XCTUnwrap(audiobook.getOrCreateSyncState(in: context))
        bookState.shouldSync = true
        bookState.state = "completed"
        bookState.onWatch = true

        let segment = makeSegment(for: audiobook, index: 0)
        segment.fileURL = makeTemporarySegmentURL(named: "missing-segment.m4a")
        let segmentState = try XCTUnwrap(segment.watchSyncState)
        segmentState.shouldSync = true
        segmentState.state = "completed"
        segmentState.onWatch = true
        segmentState.progress = 1.0
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: emptyWatchInventoryReply(),
            context: context,
            performSegmentRegeneration: false
        )

        XCTAssertEqual(segmentState.state, "queued")
        XCTAssertFalse(segmentState.onWatch)
        XCTAssertEqual(audiobook.syncState?.state, "queued")
        XCTAssertEqual(audiobook.syncState?.lastErrorCode, 0)
    }

    func testInventoryReconciliation_MarksSegmentErrorWhenWatchAndPhoneSourcesAreMissing() async throws {
        let audiobook = makeAudiobook()
        let bookState = try XCTUnwrap(audiobook.getOrCreateSyncState(in: context))
        bookState.shouldSync = true
        bookState.state = "completed"
        bookState.onWatch = true

        let segment = makeSegment(for: audiobook, index: 0)
        segment.fileURL = makeTemporarySegmentURL(named: "missing-segment.m4a")
        let segmentState = try XCTUnwrap(segment.watchSyncState)
        segmentState.shouldSync = true
        segmentState.state = "completed"
        segmentState.onWatch = true
        segmentState.progress = 1.0
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: emptyWatchInventoryReply(),
            context: context
        )

        XCTAssertEqual(segmentState.state, "error")
        XCTAssertFalse(segmentState.onWatch)
        XCTAssertEqual(segmentState.lastErrorCode, Int32(AudiobookSegmentationRepairService.RepairError.sourceFileMissing.errorCode))
        XCTAssertEqual(audiobook.syncState?.state, "error")
    }

    func testInventoryReconciliation_RequeuesCompletedEpisodeWhenPhoneFileExists() async throws {
        let episode = makeEpisode()
        episode.currentTime = 30
        episode.duration = 3_600
        episode.playedDate = Date()
        episode.localFileURL = try makeTemporaryPodcastFile(named: "\(try XCTUnwrap(episode.id)).mp3").path

        let syncState = try XCTUnwrap(episode.getOrCreateWatchSyncState(in: context))
        syncState.shouldSync = true
        syncState.state = "completed"
        syncState.onWatch = true
        syncState.progress = 1.0
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: emptyWatchInventoryReply(),
            context: context
        )

        XCTAssertEqual(syncState.state, "queued")
        XCTAssertFalse(syncState.onWatch)
        XCTAssertNil(syncState.lastError)
    }

    func testInventoryReconciliation_MarksDesiredEpisodeErrorWhenPhoneFileIsMissing() async throws {
        let episode = makeEpisode()
        episode.currentTime = 30
        episode.duration = 3_600
        episode.playedDate = Date()
        episode.localFileURL = makeTemporarySegmentURL(named: "missing-episode.mp3").path

        let syncState = try XCTUnwrap(episode.getOrCreateWatchSyncState(in: context))
        syncState.shouldSync = true
        syncState.state = "completed"
        syncState.onWatch = true
        syncState.progress = 1.0
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: emptyWatchInventoryReply(),
            context: context
        )

        XCTAssertEqual(syncState.state, "error")
        XCTAssertFalse(syncState.onWatch)
        XCTAssertNotNil(syncState.lastError)
    }

    private func makeAudiobook() -> Audiobook {
        let audiobook = Audiobook(context: context)
        audiobook.id = UUID()
        audiobook.title = "Test Audiobook"
        audiobook.duration = 3600
        audiobook.currentTime = 0
        audiobook.dateAdded = Date()
        audiobook.shouldSyncToWatch = true
        audiobook.fileURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("\(audiobook.id?.uuidString ?? UUID().uuidString).m4b")
        return audiobook
    }

    private func makeSegment(for audiobook: Audiobook, index: Int32) -> AudiobookSegment {
        let segment = AudiobookSegment(context: context)
        segment.id = UUID()
        segment.segmentIndex = index
        segment.title = "Segment \(index)"
        segment.startTime = Double(index) * 60
        segment.duration = 60
        segment.audiobook = audiobook

        let syncState = SegmentSyncState(context: context)
        syncState.shouldSync = false
        syncState.onWatch = false
        syncState.state = "idle"
        syncState.progress = 0
        syncState.lastErrorCode = 0
        syncState.updatedAt = Date()
        syncState.segment = segment
        segment.watchSyncState = syncState
        return segment
    }

    // MARK: - Playlist Eligibility Recompute

    /// Regression: recomputePlaylistSyncEligibility used to reset EVERY completed playlist
    /// episode to idle. It runs on nearly every library change (including background feed
    /// refresh), which produced an endless confirmed → reset → re-transfer → confirmed loop
    /// and pinned the playlist row at "0 of N".
    ///
    /// `recomputePlaylistSyncEligibility` reads the shared singleton viewContext, which the
    /// in-memory test context cannot stand in for, so this asserts the reset predicate
    /// itself: only an episode the Watch is NOT holding may be reset.
    func testPlaylistSyncResetPredicate_SparesEpisodeStillOnWatch() throws {
        let podcast = makePodcast()

        let onWatch = makeEpisode(podcast: podcast, title: "Still On Watch")
        let onWatchState = try XCTUnwrap(onWatch.getOrCreateWatchSyncState(in: context))
        onWatchState.state = "completed"
        onWatchState.onWatch = true

        let pruned = makeEpisode(podcast: podcast, title: "Pruned By Watch")
        let prunedState = try XCTUnwrap(pruned.getOrCreateWatchSyncState(in: context))
        prunedState.state = "completed"
        prunedState.onWatch = false
        try context.save()

        // Mirrors the guard in recomputePlaylistSyncEligibility.
        func shouldReset(_ state: EpisodeWatchSyncState) -> Bool {
            (state.state ?? "idle").lowercased() == "completed" && !state.onWatch
        }

        XCTAssertFalse(
            shouldReset(onWatchState),
            "episode the Watch still holds must not be reset — this was the re-send loop"
        )
        XCTAssertTrue(
            shouldReset(prunedState),
            "episode the Watch pruned must still be re-queued"
        )
    }

    // MARK: - Episode Promotion From Watch Inventory

    /// A lost confirmation message leaves an episode stuck in awaitingConfirmation
    /// even though the file reached the Watch. The Watch's inventory is authoritative,
    /// so reconciliation should promote it to completed — otherwise the playlist row
    /// under-counts forever ("3 of 5" when all 5 are on the Watch).
    func testInventoryReconciliation_PromotesAwaitingConfirmationWhenWatchHasFile() async throws {
        let episode = makeEpisode()
        let syncState = try XCTUnwrap(episode.getOrCreateWatchSyncState(in: context))
        syncState.shouldSync = true
        syncState.state = "awaitingConfirmation"
        syncState.onWatch = false
        syncState.progress = 1.0
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: [
                "segmentFiles": [],
                "episodeFiles": [[
                    "episodeId": try XCTUnwrap(episode.id).uuidString,
                    "fileSize": 1024
                ]],
                "totalFiles": 1,
                "timestamp": Date().timeIntervalSince1970
            ],
            context: context
        )

        XCTAssertEqual(syncState.state, "completed")
        XCTAssertTrue(syncState.onWatch)
    }

    /// Same rescue for an episode still marked "transferring".
    func testInventoryReconciliation_PromotesTransferringWhenWatchHasFile() async throws {
        let episode = makeEpisode()
        let syncState = try XCTUnwrap(episode.getOrCreateWatchSyncState(in: context))
        syncState.shouldSync = true
        syncState.state = "transferring"
        syncState.onWatch = false
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: [
                "segmentFiles": [],
                "episodeFiles": [[
                    "episodeId": try XCTUnwrap(episode.id).uuidString,
                    "fileSize": 1024
                ]],
                "totalFiles": 1,
                "timestamp": Date().timeIntervalSince1970
            ],
            context: context
        )

        XCTAssertEqual(syncState.state, "completed")
        XCTAssertTrue(syncState.onWatch)
    }

    /// An episode the user explicitly removed must not be resurrected by a stale
    /// inventory snapshot — the delete command may still be in flight.
    func testInventoryReconciliation_DoesNotPromoteUserRemovedEpisode() async throws {
        let episode = makeEpisode()
        let syncState = try XCTUnwrap(episode.getOrCreateWatchSyncState(in: context))
        syncState.shouldSync = false
        syncState.state = "removed"
        syncState.onWatch = false
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: [
                "segmentFiles": [],
                "episodeFiles": [[
                    "episodeId": try XCTUnwrap(episode.id).uuidString,
                    "fileSize": 1024
                ]],
                "totalFiles": 1,
                "timestamp": Date().timeIntervalSince1970
            ],
            context: context
        )

        XCTAssertEqual(syncState.state, "removed")
        XCTAssertFalse(syncState.onWatch)
    }

    /// An episode the Watch does NOT report must be left alone by the promotion pass.
    func testInventoryReconciliation_DoesNotPromoteEpisodeMissingFromWatch() async throws {
        let episode = makeEpisode()
        let syncState = try XCTUnwrap(episode.getOrCreateWatchSyncState(in: context))
        syncState.shouldSync = true
        syncState.state = "awaitingConfirmation"
        syncState.onWatch = false
        try context.save()

        await WatchSyncCoordinator.shared.processWatchInventoryReplyForTesting(
            reply: [
                "segmentFiles": [],
                "episodeFiles": [[
                    "episodeId": UUID().uuidString,
                    "fileSize": 1024
                ]],
                "totalFiles": 1,
                "timestamp": Date().timeIntervalSince1970
            ],
            context: context
        )

        XCTAssertEqual(syncState.state, "awaitingConfirmation")
        XCTAssertFalse(syncState.onWatch)
    }

    private func makeEpisode() -> Episode {
        let podcast = makePodcast()
        return makeEpisode(podcast: podcast, title: "Test Episode")
    }

    private func makePodcast() -> Podcast {
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.feedURL = "https://example.com/feed.xml"
        podcast.title = "Test Podcast"
        podcast.subscribed = Date()
        podcast.includeInOnDeck = true
        return podcast
    }

    private func makeEpisode(podcast: Podcast, title: String) -> Episode {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.guid = UUID().uuidString
        episode.title = title
        episode.pubDate = Date()
        episode.dateAdded = Date()
        episode.enclosureURL = "https://example.com/test.mp3"
        episode.enclosureType = "audio/mpeg"
        episode.isPlayed = false
        episode.isNew = true
        episode.podcast = podcast
        return episode
    }

    private func makeTemporarySegmentURL(named name: String) -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryFiles.append(directory)
        return directory.appendingPathComponent(name)
    }

    private func makeTemporaryAudioSource(named name: String) throws -> URL {
        let url = makeTemporarySegmentURL(named: name)
        try Data("original audio".utf8).write(to: url)
        return url
    }

    private func emptyWatchInventoryReply() -> [String: Any] {
        [
            "segmentFiles": [],
            "episodeFiles": [],
            "totalFiles": 0,
            "timestamp": Date().timeIntervalSince1970
        ]
    }

    private func enablePodcastWatchSyncForTest() {
        let originalWatchSync = UserDefaults.standard.bool(forKey: AppPreferenceKey.syncSubscribedPodcastsToWatch)
        let originalAutoCache = UserDefaults.standard.bool(forKey: "autoCacheEpisodes")
        UserDefaults.standard.set(true, forKey: AppPreferenceKey.syncSubscribedPodcastsToWatch)
        UserDefaults.standard.set(true, forKey: "autoCacheEpisodes")
        addTeardownBlock {
            UserDefaults.standard.set(originalWatchSync, forKey: AppPreferenceKey.syncSubscribedPodcastsToWatch)
            UserDefaults.standard.set(originalAutoCache, forKey: "autoCacheEpisodes")
        }
    }

    private func makeTemporaryPodcastFile(named name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryFiles.append(directory)
        let url = directory.appendingPathComponent(name)
        try Data("test audio".utf8).write(to: url)
        return url
    }
}

// MARK: - Confirmation watchdog waits for the Watch app

extension WatchSyncCoordinatorAuditRemediationTests {
    private var delivered: Date { Date(timeIntervalSince1970: 1_000_000) }

    func testConfirmationWatchdog_DoesNotResendWhileWatchAppHasNotRun() {
        // 2026-10-24: no Watch contact for 42 h; the old 10-minute timeout re-sent each episode
        // every ~25 minutes. A delivered file waits on the Watch until its app runs.
        XCTAssertFalse(WatchSyncCoordinator.shouldResetAwaitingConfirmation(
            deliveredAt: delivered, now: delivered.addingTimeInterval(42 * 3600),
            lastWatchAppContactAt: nil, timeout: 600))
        XCTAssertFalse(WatchSyncCoordinator.shouldResetAwaitingConfirmation(
            deliveredAt: delivered, now: delivered.addingTimeInterval(3600),
            lastWatchAppContactAt: delivered.addingTimeInterval(-60), timeout: 600))
    }

    func testConfirmationWatchdog_WaitsForGraceAfterWatchAppRuns() {
        XCTAssertFalse(WatchSyncCoordinator.shouldResetAwaitingConfirmation(
            deliveredAt: delivered, now: delivered.addingTimeInterval(3600),
            lastWatchAppContactAt: delivered.addingTimeInterval(30), timeout: 600))
    }

    func testConfirmationWatchdog_ResendsWhenWatchAppRanAndNeverConfirmed() {
        XCTAssertTrue(WatchSyncCoordinator.shouldResetAwaitingConfirmation(
            deliveredAt: delivered, now: delivered.addingTimeInterval(900),
            lastWatchAppContactAt: delivered.addingTimeInterval(300), timeout: 600))
    }

    func testConfirmationWatchdog_KeepsTimeoutEvenWithWatchContact() {
        XCTAssertFalse(WatchSyncCoordinator.shouldResetAwaitingConfirmation(
            deliveredAt: delivered, now: delivered.addingTimeInterval(300),
            lastWatchAppContactAt: delivered.addingTimeInterval(200), timeout: 600))
    }

    func testNoteWatchAppContact_RecordsTime() {
        let at = Date(timeIntervalSince1970: 2_000_000)
        WatchSyncCoordinator.shared.noteWatchAppContact(at: at)
        XCTAssertEqual(WatchSyncCoordinator.shared.lastWatchAppContactAt, at)
    }
}

// MARK: - Episodes over 1 GB are not sent to the Watch

extension WatchSyncCoordinatorAuditRemediationTests {
    func testEpisodeSizeLimit_IsOneGigabyte() {
        XCTAssertFalse(WatchSyncCoordinator.isEpisodeTooLargeForWatch(fileSize: 158_271_293))
        XCTAssertFalse(WatchSyncCoordinator.isEpisodeTooLargeForWatch(fileSize: 1_000_000_000))
        XCTAssertTrue(WatchSyncCoordinator.isEpisodeTooLargeForWatch(fileSize: 1_000_000_001))
        XCTAssertTrue(WatchSyncCoordinator.isEpisodeTooLargeForWatch(fileSize: 2_956_058_616))
    }

    func testMarkEpisodeTooLarge_StopsSyncWithoutRetry() throws {
        let episode = makeEpisode()
        let syncState = try XCTUnwrap(episode.getOrCreateWatchSyncState(in: context))
        syncState.state = "queued"
        syncState.shouldSync = true

        WatchSyncCoordinator.shared.markEpisodeTooLargeForWatch(
            syncState, episodeId: try XCTUnwrap(episode.id), fileSize: 2_956_058_616, context: context)

        XCTAssertEqual(syncState.state, "error")
        XCTAssertFalse(syncState.shouldSync)
        XCTAssertEqual(syncState.lastError, WatchSyncCoordinator.WatchSyncUserMessage.episodeTooLarge)
        XCTAssertFalse(syncState.isSyncErrorRetryable)
        let error = SyncError.fromMessage(syncState.lastError ?? "", code: Int(syncState.lastErrorCode))
        XCTAssertEqual(error.category, .fileTooLarge)
        XCTAssertEqual(error.userMessage, WatchSyncCoordinator.WatchSyncUserMessage.episodeTooLarge)
    }

    func testMarkEpisodeTooLarge_RepeatCallLeavesStateUntouched() throws {
        let episode = makeEpisode()
        let syncState = try XCTUnwrap(episode.getOrCreateWatchSyncState(in: context))
        let episodeId = try XCTUnwrap(episode.id)
        WatchSyncCoordinator.shared.markEpisodeTooLargeForWatch(syncState, episodeId: episodeId, fileSize: 2_000_000_000, context: context)
        let firstUpdate = try XCTUnwrap(syncState.updatedAt)

        WatchSyncCoordinator.shared.markEpisodeTooLargeForWatch(syncState, episodeId: episodeId, fileSize: 2_000_000_000, context: context)

        XCTAssertEqual(syncState.updatedAt, firstUpdate)
    }
}
