import XCTest
import CoreData
@testable import Audara

@MainActor
final class StorageMaintenanceTests: XCTestCase {

    private enum StorageLocation {
        case applicationSupport
        case documents
    }

    private var persistenceController: PersistenceController!
    private var viewContext: NSManagedObjectContext!
    private var createdPodcastDirectories: [URL] = []
    private var savedDefaults: [String: Any?] = [:]
    /// Podcast files the app container already held, moved aside for the test.
    private var setAsidePodcastRoots: [(original: URL, holding: URL)] = []

    override func setUp() {
        super.setUp()
        setAsideExistingPodcastStorage()
        persistenceController = PersistenceController(inMemory: true)
        viewContext = persistenceController.viewContext
        saveDefaultValue(for: "maxStorageMB")
        saveDefaultValue(for: "autoDownloadKeepLatestCount")
        saveDefaultValue(for: StorageService.lastPodcastStorageMaintenanceAtKey)
        saveDefaultValue(for: StorageService.lastPodcastOrphanScanAtKey)
        saveDefaultValue(for: StorageService.podcastBackupExclusionMigrationVersionKey)
        UserDefaults.standard.removeObject(forKey: StorageService.lastPodcastStorageMaintenanceAtKey)
        UserDefaults.standard.removeObject(forKey: StorageService.lastPodcastOrphanScanAtKey)
        UserDefaults.standard.removeObject(forKey: StorageService.podcastBackupExclusionMigrationVersionKey)
    }

    override func tearDown() {
        let fileManager = FileManager.default
        for directory in createdPodcastDirectories {
            try? fileManager.removeItem(at: directory)
        }
        createdPodcastDirectories.removeAll()
        restoreExistingPodcastStorage()

        for (key, value) in savedDefaults {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        savedDefaults.removeAll()

        viewContext = nil
        persistenceController = nil
        super.tearDown()
    }

    func testPerformPodcastStorageMaintenance_DoesNotEvictBelowHardCapWhenManyFilesExist() async throws {
        UserDefaults.standard.set(10_000, forKey: "maxStorageMB")

        for index in 0..<21 {
            try createCompletedDownload(
                title: "Auto Cache \(index)",
                source: "auto-cache",
                completedAt: Date().addingTimeInterval(TimeInterval(-index)),
                isPlayed: false,
                fileSize: 120_000
            )
        }
        try viewContext.save()

        let result = await StorageService.shared.performPodcastStorageMaintenance(
            container: persistenceController.container,
            bypassGeneralThrottle: true,
            allowOrphanScan: false,
            referenceDate: Date()
        )

        XCTAssertTrue(result.didRunMaintenance)
        XCTAssertEqual(result.autoCacheEvictions, 0)
        XCTAssertEqual(result.hardCapBytesFreed, 0)
        let downloadCount = await completedDownloadCount()
        XCTAssertEqual(downloadCount, 21)
    }

    func testProtectedReadinessEpisodeIDs_ProtectInProgressEpisodesEvenWhenHiddenFromContinueListening() throws {
        UserDefaults.standard.set(10_000, forKey: "maxStorageMB")

        let now = Date()
        for index in 0..<9 {
            createAudiobookContinueListeningItem(
                title: "Book \(index)",
                lastPlayedAt: now.addingTimeInterval(TimeInterval(-(index + 1))),
                currentTime: 300
            )
        }

        let visibleEpisode = try createCompletedDownload(
            title: "Visible Episode",
            source: "auto-cache",
            completedAt: now.addingTimeInterval(-20),
            isPlayed: false,
            fileSize: 120_000
        )
        visibleEpisode.currentTime = 120
        visibleEpisode.playedDate = now.addingTimeInterval(-20)
        visibleEpisode.podcast?.includeInOnDeck = false

        let hiddenEpisode = try createCompletedDownload(
            title: "Hidden Episode",
            source: "auto-cache",
            completedAt: now.addingTimeInterval(-30),
            isPlayed: false,
            fileSize: 120_000
        )
        hiddenEpisode.currentTime = 120
        hiddenEpisode.playedDate = now.addingTimeInterval(-30)
        hiddenEpisode.podcast?.includeInOnDeck = false

        try viewContext.save()

        let protectedIDs = StorageService.shared.protectedReadinessEpisodeIDs(
            context: viewContext,
            referenceDate: now
        )

        XCTAssertTrue(protectedIDs.contains(visibleEpisode.objectID))
        // Pushed out of the combined Continue Listening row, but still in progress:
        // clean-up must not delete it (it used to, forcing a re-download or stream).
        XCTAssertTrue(protectedIDs.contains(hiddenEpisode.objectID))
    }

    func testAutomaticRetryCooldown_ReenablesRetryAfterCooldown() throws {
        let podcast = Podcast(context: viewContext)
        podcast.id = UUID()
        podcast.title = "Retry Podcast"

        let episode = Episode(context: viewContext)
        episode.id = UUID()
        episode.title = "Retry Episode"
        episode.podcast = podcast

        let download = Download(context: viewContext)
        download.id = UUID()
        download.episode = episode
        download.status = "failed"
        download.retryCount = 3
        download.nextAutoRetryAt = Date().addingTimeInterval(60)

        XCTAssertFalse(PodcastDownloadManager.isAutomaticRetryAllowed(for: download, now: Date()))

        download.nextAutoRetryAt = Date().addingTimeInterval(-60)
        XCTAssertTrue(PodcastDownloadManager.isAutomaticRetryAllowed(for: download, now: Date()))

        download.retryCount = -1
        download.nextAutoRetryAt = nil
        XCTAssertFalse(PodcastDownloadManager.isAutomaticRetryAllowed(for: download, now: Date()))
    }

    func testAutomaticRetryCooldown_StorageBlockCanRetryOnceCapacityIsAvailable() throws {
        let podcast = Podcast(context: viewContext)
        podcast.id = UUID()
        podcast.title = "Retry Podcast"

        let episode = Episode(context: viewContext)
        episode.id = UUID()
        episode.title = "Retry Episode"
        episode.podcast = podcast

        let download = Download(context: viewContext)
        download.id = UUID()
        download.episode = episode
        download.status = "failed"
        download.retryCount = 0
        download.nextAutoRetryAt = Date().addingTimeInterval(6 * 60 * 60)
        download.lastError = "Podcast storage cap reached"

        XCTAssertFalse(PodcastDownloadManager.isAutomaticRetryAllowed(for: download, now: Date()))
        XCTAssertTrue(
            PodcastDownloadManager.isAutomaticRetryAllowed(
                for: download,
                now: Date(),
                bypassCooldownForStorageBlock: true
            )
        )
    }

    func testPerformPodcastStorageMaintenance_UsesCadenceForGeneralAndOrphanPasses() async {
        UserDefaults.standard.set(10_000, forKey: "maxStorageMB")
        let start = Date(timeIntervalSince1970: 1_000_000)

        let first = await StorageService.shared.performPodcastStorageMaintenance(
            container: persistenceController.container,
            allowOrphanScan: true,
            referenceDate: start
        )
        let second = await StorageService.shared.performPodcastStorageMaintenance(
            container: persistenceController.container,
            allowOrphanScan: true,
            referenceDate: start.addingTimeInterval(10 * 60)
        )
        let third = await StorageService.shared.performPodcastStorageMaintenance(
            container: persistenceController.container,
            allowOrphanScan: true,
            referenceDate: start.addingTimeInterval(16 * 60)
        )
        let fourth = await StorageService.shared.performPodcastStorageMaintenance(
            container: persistenceController.container,
            allowOrphanScan: true,
            referenceDate: start.addingTimeInterval(8 * 24 * 60 * 60)
        )

        XCTAssertTrue(first.didRunMaintenance)
        XCTAssertTrue(first.didRunOrphanScan)
        XCTAssertFalse(second.didRunMaintenance)
        XCTAssertFalse(second.didRunOrphanScan)
        XCTAssertTrue(third.didRunMaintenance)
        XCTAssertFalse(third.didRunOrphanScan)
        XCTAssertTrue(fourth.didRunMaintenance)
        XCTAssertTrue(fourth.didRunOrphanScan)
    }

    func testPodcastStorageDashboardSnapshot_ClassifiesManagedLegacyAndUntrackedFiles() async throws {
        UserDefaults.standard.set(10_000, forKey: "maxStorageMB")

        try createCompletedDownload(
            title: "Auto New",
            source: "auto-new",
            completedAt: Date(),
            isPlayed: false,
            fileSize: 120_000
        )
        try createCompletedDownload(
            title: "Auto Cache",
            source: "auto-cache",
            completedAt: Date().addingTimeInterval(-10),
            isPlayed: false,
            fileSize: 230_000
        )
        try createCompletedDownload(
            title: "Manual Legacy",
            source: "manual",
            completedAt: Date().addingTimeInterval(-20),
            isPlayed: false,
            fileSize: 340_000,
            storageLocation: .documents
        )
        try createCompletedDownload(
            title: "Missing Managed",
            source: "manual",
            completedAt: Date().addingTimeInterval(-30),
            isPlayed: false,
            fileSize: 0,
            writeFile: false
        )
        _ = try createUntrackedPodcastFile(fileSize: 450_000, storageLocation: .applicationSupport)
        try viewContext.save()

        let snapshot = await StorageService.shared.podcastStorageDashboardSnapshot(
            container: persistenceController.container
        )

        XCTAssertEqual(snapshot.autoNew.fileCount, 1)
        XCTAssertEqual(snapshot.autoNew.bytes, 120_000)
        XCTAssertEqual(snapshot.autoCache.fileCount, 1)
        XCTAssertEqual(snapshot.autoCache.bytes, 230_000)
        XCTAssertEqual(snapshot.manual.fileCount, 1)
        XCTAssertEqual(snapshot.manual.bytes, 340_000)
        XCTAssertEqual(snapshot.untracked.fileCount, 1)
        XCTAssertEqual(snapshot.untracked.bytes, 450_000)
        XCTAssertEqual(snapshot.totalPodcastsBytes, 1_140_000)
        XCTAssertEqual(snapshot.totalPodcastFileCount, 4)
    }

    func testPerformPodcastStorageMaintenance_ReportsFreedBytesAndRemovesUntrackedFiles() async throws {
        UserDefaults.standard.set(10_000, forKey: "maxStorageMB")

        let first = try createUntrackedPodcastFile(fileSize: 111_000, storageLocation: .applicationSupport)
        let second = try createUntrackedPodcastFile(fileSize: 222_000, storageLocation: .documents)
        // Orphans are only deleted once untouched for the grace period.
        let longAgo = Date().addingTimeInterval(-2 * StorageService.orphanDeletionGracePeriod)
        for url in [first, second] {
            try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: url.path)
        }

        let before = await StorageService.shared.podcastStorageDashboardSnapshot(
            container: persistenceController.container
        )
        XCTAssertEqual(before.untracked.fileCount, 2)
        XCTAssertEqual(before.untracked.bytes, 333_000)

        let result = await StorageService.shared.performPodcastStorageMaintenance(
            container: persistenceController.container,
            bypassGeneralThrottle: true,
            allowOrphanScan: true,
            bypassOrphanScanThrottle: true,
            referenceDate: Date()
        )

        XCTAssertTrue(result.didRunMaintenance)
        XCTAssertTrue(result.didRunOrphanScan)
        XCTAssertEqual(result.orphanFilesDeleted, 2)
        XCTAssertEqual(result.orphanBytesFreed, 333_000)

        let after = await StorageService.shared.podcastStorageDashboardSnapshot(
            container: persistenceController.container
        )
        XCTAssertEqual(after.untracked.fileCount, 0)
        XCTAssertEqual(after.untracked.bytes, 0)
    }

    func testSetExcludedFromBackup_MarksPodcastFile() throws {
        let fileURL = try createUntrackedPodcastFile(fileSize: 4_096, storageLocation: .applicationSupport)

        XCTAssertNotEqual(try backupExclusionValue(for: fileURL), true)

        try StorageService.shared.setExcludedFromBackup(for: fileURL)

        XCTAssertEqual(try backupExclusionValue(for: fileURL), true)
    }

    func testExcludeExistingPodcastFilesFromBackupIfNeeded_UpdatesPodcastRootsOnlyAndRespectsVersionGate() async throws {
        let applicationSupportPodcast = try createUntrackedPodcastFile(fileSize: 1_024, storageLocation: .applicationSupport)
        let legacyPodcast = try createUntrackedPodcastFile(fileSize: 2_048, storageLocation: .documents)
        let audiobookFile = try createAudiobookFile(fileSize: 512)
        let segmentFile = try createSegmentFile(fileSize: 256)

        let firstRun = await StorageService.shared.excludeExistingPodcastFilesFromBackupIfNeeded()
        let secondRun = await StorageService.shared.excludeExistingPodcastFilesFromBackupIfNeeded()

        XCTAssertEqual(firstRun, 2)
        XCTAssertEqual(secondRun, 0)
        XCTAssertEqual(
            UserDefaults.standard.integer(forKey: StorageService.podcastBackupExclusionMigrationVersionKey),
            StorageService.podcastBackupExclusionMigrationVersion
        )
        XCTAssertEqual(try backupExclusionValue(for: applicationSupportPodcast), true)
        XCTAssertEqual(try backupExclusionValue(for: legacyPodcast), true)
        XCTAssertNotEqual(try backupExclusionValue(for: audiobookFile), true)
        XCTAssertNotEqual(try backupExclusionValue(for: segmentFile), true)
    }

    func testPerformPodcastStorageMaintenance_RunsBackupExclusionMigrationWhenOtherPassesAreThrottled() async throws {
        UserDefaults.standard.set(Date(), forKey: StorageService.lastPodcastStorageMaintenanceAtKey)
        UserDefaults.standard.set(Date(), forKey: StorageService.lastPodcastOrphanScanAtKey)
        let fileURL = try createUntrackedPodcastFile(fileSize: 8_192, storageLocation: .applicationSupport)

        let result = await StorageService.shared.performPodcastStorageMaintenance(
            container: persistenceController.container,
            allowOrphanScan: false,
            referenceDate: Date()
        )

        XCTAssertFalse(result.didRunMaintenance)
        XCTAssertFalse(result.didRunOrphanScan)
        XCTAssertEqual(try backupExclusionValue(for: fileURL), true)
        XCTAssertEqual(
            UserDefaults.standard.integer(forKey: StorageService.podcastBackupExclusionMigrationVersionKey),
            StorageService.podcastBackupExclusionMigrationVersion
        )
    }

    private func saveDefaultValue(for key: String) {
        savedDefaults[key] = UserDefaults.standard.object(forKey: key)
    }

    @discardableResult
    private func createCompletedDownload(
        title: String,
        source: String,
        completedAt: Date,
        isPlayed: Bool,
        fileSize: Int,
        storageLocation: StorageLocation = .applicationSupport,
        writeFile: Bool = true
    ) throws -> Episode {
        let storage = StorageService.shared

        let podcast = Podcast(context: viewContext)
        podcast.id = UUID()
        podcast.title = "Podcast \(title)"
        podcast.includeInOnDeck = true
        podcast.feedURL = "https://example.com/feed/\(title)"
        podcast.subscribed = Date()

        let episode = Episode(context: viewContext)
        episode.id = UUID()
        episode.title = title
        episode.podcast = podcast
        episode.guid = "test-guid-\(title)"
        episode.enclosureURL = "https://example.com/episode/\(title)"
        episode.pubDate = completedAt
        episode.dateAdded = completedAt
        episode.isPlayed = isPlayed
        episode.isNew = !isPlayed
        episode.playedDate = isPlayed ? completedAt : nil

        guard let podcastId = podcast.id else {
            XCTFail("Expected podcast id")
            return episode
        }
        let fileURL: URL
        switch storageLocation {
        case .applicationSupport:
            createdPodcastDirectories.append(storage.episodesDir(for: podcastId))
            guard let appSupportFileURL = storage.episodeFileURL(for: episode) else {
                XCTFail("Expected episode file URL")
                return episode
            }
            fileURL = appSupportFileURL
        case .documents:
            let legacyDirectory = storage.resolveDocuments(relativePath: "Podcasts/\(podcastId.uuidString)")
            try FileManager.default.createDirectory(at: legacyDirectory, withIntermediateDirectories: true)
            createdPodcastDirectories.append(legacyDirectory)
            fileURL = legacyDirectory.appendingPathComponent("\(episode.id?.uuidString ?? UUID().uuidString).mp3")
        }

        if writeFile {
            try Data(repeating: 0x5A, count: fileSize).write(to: fileURL)
        }

        switch storageLocation {
        case .applicationSupport:
            episode.localFileURL = storage.makeRelative(fileURL)
        case .documents:
            episode.localFileURL = storage.makeDocumentsRelative(fileURL)
        }

        let download = Download(context: viewContext)
        download.id = UUID()
        download.episode = episode
        download.status = "completed"
        download.downloadSource = source
        download.completedAt = completedAt
        download.progress = 1.0
        download.taskIdentifier = 0
        return episode
    }


    /// The unit tests run inside the real app, whose container may already hold
    /// downloaded episodes (anything the simulator's app downloaded). Those files would
    /// count as "untracked" against this test's empty in-memory store, and the orphan
    /// scan would delete them. Move the podcast roots aside for each test and put
    /// them back afterwards so results do not depend on what the simulator holds.
    private func setAsideExistingPodcastStorage() {
        let fileManager = FileManager.default
        let storage = StorageService.shared
        for root in [storage.podcastsDir(), storage.legacyPodcastsDir()] {
            guard fileManager.fileExists(atPath: root.path) else { continue }
            let holding = fileManager.temporaryDirectory
                .appendingPathComponent("StorageMaintenanceTests-\(UUID().uuidString)", isDirectory: true)
            do {
                try fileManager.moveItem(at: root, to: holding)
                setAsidePodcastRoots.append((root, holding))
            } catch {
                XCTFail("Could not set aside existing podcast storage at \(root.path): \(error)")
            }
        }
    }

    private func restoreExistingPodcastStorage() {
        let fileManager = FileManager.default
        for entry in setAsidePodcastRoots {
            try? fileManager.removeItem(at: entry.original)
            do {
                try fileManager.moveItem(at: entry.holding, to: entry.original)
            } catch {
                XCTFail("Could not restore podcast storage to \(entry.original.path): \(error)")
            }
        }
        setAsidePodcastRoots.removeAll()
    }

    @discardableResult
    private func createUntrackedPodcastFile(
        fileSize: Int,
        storageLocation: StorageLocation
    ) throws -> URL {
        let storage = StorageService.shared
        let podcastId = UUID()
        let episodeId = UUID()

        let directory: URL
        switch storageLocation {
        case .applicationSupport:
            directory = storage.episodesDir(for: podcastId)
        case .documents:
            directory = storage.resolveDocuments(relativePath: "Podcasts/\(podcastId.uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        createdPodcastDirectories.append(directory)

        let fileURL = directory.appendingPathComponent("\(episodeId.uuidString).mp3")
        try Data(repeating: 0x7F, count: fileSize).write(to: fileURL)
        return fileURL
    }

    private func createAudiobookFile(fileSize: Int) throws -> URL {
        let storage = StorageService.shared
        let audiobookDirectory = storage.audiobooksDir().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: audiobookDirectory, withIntermediateDirectories: true)
        createdPodcastDirectories.append(audiobookDirectory)

        let fileURL = audiobookDirectory.appendingPathComponent("original.mp3")
        try Data(repeating: 0x33, count: fileSize).write(to: fileURL)
        return fileURL
    }

    private func createAudiobookContinueListeningItem(
        title: String,
        lastPlayedAt: Date,
        currentTime: Double
    ) {
        let audiobook = Audiobook(context: viewContext)
        audiobook.id = UUID()
        audiobook.title = title
        audiobook.dateAdded = lastPlayedAt
        audiobook.fileURL = URL(fileURLWithPath: "/tmp/\(UUID().uuidString).mp3")
        audiobook.currentTime = currentTime
        audiobook.lastPlayedDate = lastPlayedAt
        audiobook.isCompleted = false
    }

    private func createSegmentFile(fileSize: Int) throws -> URL {
        let segmentDirectory = StorageService.shared.segmentsDir(for: UUID())
        createdPodcastDirectories.append(segmentDirectory)

        let fileURL = segmentDirectory.appendingPathComponent("seg_0.m4a")
        try Data(repeating: 0x11, count: fileSize).write(to: fileURL)
        return fileURL
    }

    private func backupExclusionValue(for fileURL: URL) throws -> Bool? {
        try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    }

    private func completedDownloadCount() async -> Int {
        let backgroundContext = persistenceController.container.newBackgroundContext()
        return await backgroundContext.perform {
            let request = NSFetchRequest<Download>(entityName: "Download")
            request.predicate = NSPredicate(format: "status == %@", "completed")
            return (try? backgroundContext.count(for: request)) ?? 0
        }
    }
}

@MainActor
final class AppDelegateStorageMaintenanceTests: XCTestCase {

    override func tearDown() {
        clearBackgroundRefreshDiagnostics()
        super.tearDown()
    }

    func testExecuteBackgroundPrefetchWorkflow_WaitsForMaintenanceBeforeCompletion() async {
        let delegate = AppDelegate()
        var events: [String] = []

        await delegate.executeBackgroundPrefetchWorkflow(
            prefetch: {
                events.append("prefetch")
            },
            maintenance: {
                events.append("maintenance-start")
                try? await Task.sleep(for: .milliseconds(50))
                events.append("maintenance-end")
            },
            scheduleNext: {
                events.append("schedule")
            },
            markComplete: { success in
                events.append("complete-\(success)")
            }
        )

        XCTAssertEqual(
            events,
            ["prefetch", "maintenance-start", "maintenance-end", "schedule", "complete-true"]
        )
    }

    func testExecuteBackgroundFeedRefreshWorkflow_CompletesWhenRefreshIsSkipped() async {
        let delegate = AppDelegate()
        var events: [String] = []

        await delegate.executeBackgroundFeedRefreshWorkflow(
            scheduleNext: {
                events.append("schedule")
            },
            startRefreshIfAllowed: {
                events.append("start")
                return nil
            },
            refreshAll: {
                XCTFail("Skipped background refresh should not refresh feeds")
                return RefreshSummary(successfulFeeds: 0, failedFeeds: 1, totalNewEpisodes: 0)
            },
            finishRefresh: { _, _ in
                XCTFail("Skipped background refresh should not finish a token")
            },
            runWatchWork: {
                XCTFail("Skipped background refresh should not run watch follow-up work")
            },
            markComplete: { success in
                events.append("complete-\(success)")
            }
        )

        XCTAssertEqual(events, ["schedule", "start", "complete-true"])
        XCTAssertNotNil(UserDefaults.standard.object(forKey: BackgroundRefreshDiagnostics.lastSkippedAt))
    }

    func testExecuteBackgroundFeedRefreshWorkflow_RecordsSuccessfulSummaryAndRunsFollowUpWork() async {
        let delegate = AppDelegate()
        let token = UUID()
        var events: [String] = []

        await delegate.executeBackgroundFeedRefreshWorkflow(
            scheduleNext: {
                events.append("schedule")
            },
            startRefreshIfAllowed: {
                events.append("start")
                return token
            },
            refreshAll: {
                events.append("refresh")
                return RefreshSummary(successfulFeeds: 2, failedFeeds: 0, totalNewEpisodes: 3)
            },
            finishRefresh: { receivedToken, success in
                XCTAssertEqual(receivedToken, token)
                events.append("finish-\(success)")
            },
            runWatchWork: {
                events.append("watch")
            },
            markComplete: { success in
                events.append("complete-\(success)")
            }
        )

        XCTAssertEqual(events, ["schedule", "start", "refresh", "finish-true", "watch", "complete-true"])
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: BackgroundRefreshDiagnostics.lastSummary),
            "2 ok, 0 failed, 3 new"
        )
        XCTAssertTrue(UserDefaults.standard.bool(forKey: BackgroundRefreshDiagnostics.lastCompletedSuccessfully))
        XCTAssertNotNil(UserDefaults.standard.object(forKey: BackgroundRefreshDiagnostics.lastCompletedAt))
    }

    private func clearBackgroundRefreshDiagnostics() {
        [
            BackgroundRefreshDiagnostics.lastRegistrationAt,
            BackgroundRefreshDiagnostics.lastRegistrationSucceeded,
            BackgroundRefreshDiagnostics.lastSubmissionAt,
            BackgroundRefreshDiagnostics.lastSubmissionSucceeded,
            BackgroundRefreshDiagnostics.lastSubmissionError,
            BackgroundRefreshDiagnostics.lastScheduledEarliestBeginDate,
            BackgroundRefreshDiagnostics.lastStartedAt,
            BackgroundRefreshDiagnostics.lastSkippedAt,
            BackgroundRefreshDiagnostics.lastCompletedAt,
            BackgroundRefreshDiagnostics.lastCompletedSuccessfully,
            BackgroundRefreshDiagnostics.lastSummary,
            BackgroundRefreshDiagnostics.backgroundRefreshStatus
        ].forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }
}
