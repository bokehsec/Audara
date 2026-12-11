import XCTest
@testable import Audara

/// Exercises the backup pipeline against a local directory standing in for the
/// ubiquitous container, so the whole flow is testable without an iCloud
/// entitlement or a signed-in account.
final class ICloudBackupServiceTests: XCTestCase {

    private var container: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        container = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let container, FileManager.default.fileExists(atPath: container.path) {
            try FileManager.default.removeItem(at: container)
        }
        container = nil
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    private func makeExport(
        podcastCount: Int = 2,
        episodesPerPodcast: Int = 3,
        audiobookCount: Int = 1,
        exportDate: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> AudaraExport {
        let podcasts = (0..<podcastCount).map { index in
            ExportedPodcast(
                id: UUID(),
                feedURL: "https://example.com/feed\(index).xml",
                title: "Podcast \(index)",
                author: "Author \(index)",
                description: nil,
                language: nil,
                category: nil,
                showType: nil,
                refreshInterval: 0,
                autoDownload: false,
                syncToWatch: false,
                customSpeed: 1.0,
                retentionPolicy: "all",
                notificationsEnabled: false,
                episodes: (0..<episodesPerPodcast).map { episodeIndex in
                    ExportedEpisode(
                        id: UUID(),
                        guid: "guid-\(index)-\(episodeIndex)",
                        title: "Episode \(episodeIndex)",
                        description: nil,
                        pubDate: Date(timeIntervalSince1970: 1_690_000_000),
                        duration: 1800,
                        enclosureURL: "https://example.com/\(index)/\(episodeIndex).mp3",
                        enclosureType: "audio/mpeg",
                        enclosureLength: 1024,
                        seasonNumber: nil,
                        episodeNumber: nil,
                        currentTime: 42,
                        isPlayed: false,
                        isNew: true,
                        isFavorite: false,
                        playedDate: nil,
                        dateAdded: Date(timeIntervalSince1970: 1_690_000_000),
                        chapterMarkers: nil,
                        shouldSyncToWatch: false,
                        bookmarks: []
                    )
                }
            )
        }

        let audiobooks = (0..<audiobookCount).map { index in
            ExportedAudiobook(
                id: UUID(),
                title: "Book \(index)",
                author: "Author",
                description: nil,
                filename: "book\(index).m4b",
                duration: 3600,
                currentTime: 120,
                isCompleted: false,
                lastPlayedDate: nil,
                dateAdded: Date(timeIntervalSince1970: 1_690_000_000),
                localMirrorRelativePath: nil,
                shouldSyncToWatch: false,
                chapters: [],
                bookmarks: [],
                sourceParts: []
            )
        }

        return AudaraExport(
            schemaVersion: ExportSchema.currentVersion,
            exportDate: exportDate,
            appVersion: "1.0.0",
            checksum: nil,
            preferences: [:],
            audiobooks: audiobooks,
            podcasts: podcasts,
            playlists: []
        )
    }

    /// Writes a payload straight into the container, bypassing Core Data.
    @discardableResult
    private func publishFixture(exportDate: Date) throws -> BackupManifest {
        let payload = try BackupPayloadBuilder.makePayload(from: makeExport(exportDate: exportDate))
        return try ICloudBackupServiceTestHook.publish(payload: payload, to: container)
    }

    // MARK: - Payload

    func testPayloadCountsMatchExportContents() throws {
        let payload = try BackupPayloadBuilder.makePayload(
            from: makeExport(podcastCount: 3, episodesPerPodcast: 4, audiobookCount: 2)
        )

        XCTAssertEqual(payload.manifest.podcastCount, 3)
        XCTAssertEqual(payload.manifest.episodeCount, 12)
        XCTAssertEqual(payload.manifest.audiobookCount, 2)
    }

    func testPayloadChecksumMatchesLibraryBytes() throws {
        let payload = try BackupPayloadBuilder.makePayload(from: makeExport())

        // The manifest must describe the bytes actually written, otherwise
        // restore verification is meaningless.
        XCTAssertEqual(
            payload.manifest.libraryChecksum,
            ChecksumHelper.sha256Hex(of: payload.libraryData)
        )
    }

    func testPayloadOPMLContainsEveryPodcast() throws {
        let payload = try BackupPayloadBuilder.makePayload(from: makeExport(podcastCount: 4))
        let parsed = try OPMLParser().parse(payload.opmlData)

        XCTAssertEqual(parsed.count, 4)
    }

    func testPayloadLibraryJSONIsDecodable() throws {
        let payload = try BackupPayloadBuilder.makePayload(from: makeExport())

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(AudaraExport.self, from: payload.libraryData)

        XCTAssertEqual(decoded.schemaVersion, ExportSchema.currentVersion)
        XCTAssertEqual(decoded.podcasts?.count, 2)
        XCTAssertNotNil(decoded.checksum)
    }

    func testPayloadPreservesPlaybackPositions() throws {
        let payload = try BackupPayloadBuilder.makePayload(from: makeExport())

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(AudaraExport.self, from: payload.libraryData)

        // Position history is the whole point of the feature — assert it survives.
        XCTAssertEqual(decoded.podcasts?.first?.episodes.first?.currentTime, 42)
        XCTAssertEqual(decoded.audiobooks?.first?.currentTime, 120)
    }

    // MARK: - Publishing

    func testPublishWritesAllThreeFilesToLatest() throws {
        try publishFixture(exportDate: Date(timeIntervalSince1970: 1_700_000_000))

        let latest = ICloudBackupService.latestDirectory(in: container)
        for filename in [
            ICloudBackupService.libraryFilename,
            ICloudBackupService.opmlFilename,
            ICloudBackupService.manifestFilename
        ] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: latest.appendingPathComponent(filename).path),
                "Expected \(filename) in latest/"
            )
        }
    }

    func testPublishAlsoArchivesADatedCopy() throws {
        try publishFixture(exportDate: Date(timeIntervalSince1970: 1_700_000_000))

        let archive = ICloudBackupService.archiveDirectory(in: container)
        let entries = try FileManager.default.contentsOfDirectory(atPath: archive.path)
        XCTAssertEqual(entries.count, 1)
    }

    func testRepublishOverwritesLatestRatherThanAccumulating() throws {
        try publishFixture(exportDate: Date(timeIntervalSince1970: 1_700_000_000))
        try publishFixture(exportDate: Date(timeIntervalSince1970: 1_700_086_400))

        let latest = ICloudBackupService.latestDirectory(in: container)
        let entries = try FileManager.default.contentsOfDirectory(atPath: latest.path)
        XCTAssertEqual(entries.count, 3, "latest/ must hold exactly the three current files")
    }

    // MARK: - Retention

    func testRetentionKeepsOnlyTheConfiguredNumberOfArchives() throws {
        // Publish more than the retention limit, each with a distinct timestamp.
        let base = 1_700_000_000
        for day in 0..<(ICloudBackupService.retentionCount + 3) {
            try publishFixture(exportDate: Date(timeIntervalSince1970: TimeInterval(base + day * 86_400)))
        }

        let archive = ICloudBackupService.archiveDirectory(in: container)
        let entries = try FileManager.default.contentsOfDirectory(atPath: archive.path)
        XCTAssertEqual(entries.count, ICloudBackupService.retentionCount)
    }

    func testRetentionPrunesOldestFirst() throws {
        let base = 1_700_000_000
        let dates = (0..<(ICloudBackupService.retentionCount + 2)).map {
            Date(timeIntervalSince1970: TimeInterval(base + $0 * 86_400))
        }
        for date in dates { try publishFixture(exportDate: date) }

        let archive = ICloudBackupService.archiveDirectory(in: container)
        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: archive.path))

        let oldest = ICloudBackupService.archiveTimestampFormatter.string(from: dates[0])
        let newest = ICloudBackupService.archiveTimestampFormatter.string(from: dates[dates.count - 1])

        XCTAssertFalse(remaining.contains(oldest), "Oldest archive should have been pruned")
        XCTAssertTrue(remaining.contains(newest), "Newest archive must be retained")
    }

    // MARK: - Listing and restore

    func testListBackupsReturnsLatestPlusArchivesNewestFirst() throws {
        let base = 1_700_000_000
        for day in 0..<3 {
            try publishFixture(exportDate: Date(timeIntervalSince1970: TimeInterval(base + day * 86_400)))
        }

        let snapshots = ICloudBackupService.listBackups(container: container)

        XCTAssertFalse(snapshots.isEmpty)
        XCTAssertTrue(snapshots.contains { $0.isLatest })

        let dates = snapshots.map(\.manifest.createdAt)
        XCTAssertEqual(dates, dates.sorted(by: >), "Snapshots must be newest-first")
    }

    func testReadLibraryDataReturnsVerifiedBytes() throws {
        let manifest = try publishFixture(exportDate: Date(timeIntervalSince1970: 1_700_000_000))

        let snapshot = try XCTUnwrap(
            ICloudBackupService.listBackups(container: container).first { $0.isLatest }
        )
        let data = try ICloudBackupService.readLibraryData(from: snapshot)

        XCTAssertEqual(ChecksumHelper.sha256Hex(of: data), manifest.libraryChecksum)
    }

    func testReadLibraryDataRejectsTamperedBackup() throws {
        try publishFixture(exportDate: Date(timeIntervalSince1970: 1_700_000_000))

        // Corrupt the payload while leaving the manifest's checksum intact.
        let libraryURL = ICloudBackupService
            .latestDirectory(in: container)
            .appendingPathComponent(ICloudBackupService.libraryFilename)
        try Data("{\"schemaVersion\":3}".utf8).write(to: libraryURL)

        let snapshot = try XCTUnwrap(
            ICloudBackupService.listBackups(container: container).first { $0.isLatest }
        )

        XCTAssertThrowsError(try ICloudBackupService.readLibraryData(from: snapshot)) { error in
            XCTAssertEqual(error as? ICloudBackupError, .checksumMismatch)
        }
    }

    func testListBackupsIsEmptyForUntouchedContainer() {
        XCTAssertTrue(ICloudBackupService.listBackups(container: container).isEmpty)
    }

    // MARK: - Layout

    func testBackupsLiveUnderDocumentsSoTheyAreVisibleInFilesApp() {
        let latest = ICloudBackupService.latestDirectory(in: container)
        XCTAssertTrue(latest.path.contains("/Documents/Backups/"))
    }

    func testPathIncludesDeviceSlotForFutureMultiDeviceWriters() {
        let root = ICloudBackupService.deviceBackupRoot(in: container)
        XCTAssertEqual(root.lastPathComponent, ICloudBackupService.deviceSlot)
    }

    func testArchiveTimestampsSortChronologicallyByName() {
        let formatter = ICloudBackupService.archiveTimestampFormatter
        let earlier = formatter.string(from: Date(timeIntervalSince1970: 1_700_000_000))
        let later = formatter.string(from: Date(timeIntervalSince1970: 1_700_086_400))

        // Retention relies on lexical ordering equalling chronological ordering.
        XCTAssertLessThan(earlier, later)
    }
}
