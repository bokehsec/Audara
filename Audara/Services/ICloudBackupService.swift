//
//  ICloudBackupService.swift
//  Audara
//
//  Writes metadata-only library backups to the user's iCloud Drive container.
//
//  IMPORTANT — audio files are deliberately excluded. Placing audio in iCloud
//  previously caused WCErrorCodeFileAccessDenied and broke Watch sync; see the
//  one-time migration in WatchSyncCoordinator (`migrateICloudFilesToLocal`).
//  This service must never write audio, and must never re-point
//  `Audiobook.fileURL` at a ubiquitous URL.
//
//  Storage layout inside the ubiquitous container:
//
//      Documents/Backups/<deviceSlot>/
//        ├── latest/
//        │     ├── audara-library.json
//        │     ├── subscriptions.opml
//        │     └── manifest.json
//        └── archive/<timestamp>/   (retention-trimmed)
//
//  The <deviceSlot> level is present from the outset even though only the
//  iPhone writes today, so adding an iPad writer later is additive rather than
//  a layout migration.
//

import Foundation
import os

#if canImport(UIKit)
import UIKit
#endif

private let logBackup = Logger(subsystem: "com.audara.app", category: "icloud-backup")

// MARK: - Manifest

/// Sidecar written alongside each backup so a restore can verify integrity and
/// show meaningful detail without parsing the full payload.
struct BackupManifest: Codable, Equatable {
    let schemaVersion: Int
    let createdAt: Date
    let appVersion: String
    let deviceName: String
    /// SHA-256 of `audara-library.json`, matching `DataExportService`'s scheme.
    let libraryChecksum: String
    let audiobookCount: Int
    let podcastCount: Int
    let episodeCount: Int
    let playlistCount: Int
}

/// Lightweight description of a backup found in iCloud, for listing/restore UI.
struct BackupSnapshot: Identifiable, Equatable {
    var id: String { directoryURL.path }
    let directoryURL: URL
    let manifest: BackupManifest
    let isLatest: Bool
}

// MARK: - Errors

enum ICloudBackupError: LocalizedError, Equatable {
    case iCloudUnavailable
    case emptyLibrary
    case manifestUnreadable
    case checksumMismatch

    var errorDescription: String? {
        switch self {
        case .iCloudUnavailable:
            return "iCloud Drive isn’t available. Sign in to iCloud and turn on iCloud Drive in Settings to back up your library."
        case .emptyLibrary:
            return "Nothing to back up — your library is empty."
        case .manifestUnreadable:
            return "This backup’s details couldn’t be read. It may be incomplete or still downloading from iCloud."
        case .checksumMismatch:
            return "This backup appears to be damaged and can’t be restored safely."
        }
    }
}

// MARK: - Service

enum ICloudBackupService {

    // MARK: Layout constants

    static let libraryFilename = "audara-library.json"
    static let opmlFilename = "subscriptions.opml"
    static let manifestFilename = "manifest.json"

    private static let backupsDirectoryName = "Backups"
    private static let latestDirectoryName = "latest"
    private static let archiveDirectoryName = "archive"

    /// Number of dated snapshots retained under `archive/`, in addition to
    /// `latest/`. Product decision (2026-08-16): keep 5.
    static let retentionCount = 5

    // MARK: Availability

    /// Resolves the ubiquitous container root, or nil when iCloud is unavailable
    /// (signed out, iCloud Drive disabled, MDM restriction, or entitlement absent).
    ///
    /// This performs file I/O and must never be called on the main thread.
    /// Availability is expected runtime state, not an error condition — callers
    /// surface it to the user rather than treating it as a failure.
    static func containerURL(fileManager: FileManager = .default) -> URL? {
        fileManager.url(forUbiquityContainerIdentifier: nil)
    }

    /// Whether iCloud backup can currently run.
    static func isAvailable(fileManager: FileManager = .default) -> Bool {
        containerURL(fileManager: fileManager) != nil
    }

    /// Slot name for this device. Only the iPhone writes today, but the path
    /// level exists so additional writers can be added without a layout change.
    static var deviceSlot: String {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #else
        return "device"
        #endif
    }

    // MARK: Paths

    /// Root of this device's backups: `Documents/Backups/<slot>`.
    /// `Documents/` (not `Library/`) so backups are visible in the Files app —
    /// user-inspectability is a core reason for choosing file backup over CloudKit.
    static func deviceBackupRoot(in container: URL) -> URL {
        container
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent(backupsDirectoryName, isDirectory: true)
            .appendingPathComponent(deviceSlot, isDirectory: true)
    }

    static func latestDirectory(in container: URL) -> URL {
        deviceBackupRoot(in: container)
            .appendingPathComponent(latestDirectoryName, isDirectory: true)
    }

    static func archiveDirectory(in container: URL) -> URL {
        deviceBackupRoot(in: container)
            .appendingPathComponent(archiveDirectoryName, isDirectory: true)
    }

    // MARK: - Public API

    /// Runs a full backup: builds the payload, stages it locally, then publishes
    /// it into iCloud atomically and trims old archives.
    ///
    /// - Parameter container: Override for the destination root. Tests pass a
    ///   local directory so the whole pipeline is exercisable without an
    ///   entitlement or a signed-in iCloud account.
    /// - Returns: The manifest describing the backup just written.
    @discardableResult
    static func performBackup(
        container overrideContainer: URL? = nil,
        fileManager: FileManager = .default
    ) async throws -> BackupManifest {
        guard let container = overrideContainer ?? containerURL(fileManager: fileManager) else {
            throw ICloudBackupError.iCloudUnavailable
        }

        let payload = try await BackupPayloadBuilder.build()
        let manifest = try publish(payload: payload, to: container, fileManager: fileManager)

        logBackup.info("Backup published: \(manifest.audiobookCount) audiobooks, \(manifest.podcastCount) podcasts, \(manifest.episodeCount) episodes")
        return manifest
    }

    /// Lists available backups newest-first, `latest/` included.
    static func listBackups(
        container overrideContainer: URL? = nil,
        fileManager: FileManager = .default
    ) -> [BackupSnapshot] {
        guard let container = overrideContainer ?? containerURL(fileManager: fileManager) else {
            return []
        }

        var snapshots: [BackupSnapshot] = []

        let latest = latestDirectory(in: container)
        if let manifest = readManifest(in: latest, fileManager: fileManager) {
            snapshots.append(BackupSnapshot(directoryURL: latest, manifest: manifest, isLatest: true))
        }

        for directory in archivedBackupDirectories(in: container, fileManager: fileManager) {
            if let manifest = readManifest(in: directory, fileManager: fileManager) {
                snapshots.append(BackupSnapshot(directoryURL: directory, manifest: manifest, isLatest: false))
            }
        }

        return snapshots.sorted { $0.manifest.createdAt > $1.manifest.createdAt }
    }

    /// Reads and verifies a backup's library JSON, ready to hand to
    /// `DataImportService` for its existing dry-run preview and merge.
    ///
    /// Verifies the manifest checksum before returning — a truncated or
    /// partially-downloaded iCloud file must not reach the import path.
    static func readLibraryData(
        from snapshot: BackupSnapshot,
        fileManager: FileManager = .default
    ) throws -> Data {
        let libraryURL = snapshot.directoryURL.appendingPathComponent(libraryFilename)
        let data = try coordinatedRead(at: libraryURL)

        let actual = sha256Hex(of: data)
        guard actual == snapshot.manifest.libraryChecksum else {
            logBackup.error("Backup checksum mismatch at \(snapshot.directoryURL.lastPathComponent, privacy: .public)")
            throw ICloudBackupError.checksumMismatch
        }

        return data
    }

    // MARK: - Publishing

    /// Test-visible entry point to `publish`. See `ICloudBackupServiceTestHook`.
    fileprivate static func publishForTesting(
        payload: BackupPayload,
        to container: URL,
        fileManager: FileManager
    ) throws -> BackupManifest {
        try publish(payload: payload, to: container, fileManager: fileManager)
    }

    /// Stages the payload in a temporary directory, then swaps it into
    /// `latest/` and archives a dated copy. Staging first means an interrupted
    /// write can never leave a half-written `latest/`.
    private static func publish(
        payload: BackupPayload,
        to container: URL,
        fileManager: FileManager
    ) throws -> BackupManifest {
        let staging = fileManager.temporaryDirectory
            .appendingPathComponent("audara-backup-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }

        try payload.libraryData.write(to: staging.appendingPathComponent(libraryFilename), options: .atomic)
        try payload.opmlData.write(to: staging.appendingPathComponent(opmlFilename), options: .atomic)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestData = try encoder.encode(payload.manifest)
        try manifestData.write(to: staging.appendingPathComponent(manifestFilename), options: .atomic)

        let root = deviceBackupRoot(in: container)
        try createDirectoryCoordinated(at: root, fileManager: fileManager)
        try createDirectoryCoordinated(at: archiveDirectory(in: container), fileManager: fileManager)

        // Publish to latest/ via a coordinated replace.
        try replaceDirectoryCoordinated(
            source: staging,
            destination: latestDirectory(in: container),
            fileManager: fileManager
        )

        // Archive a dated copy alongside it.
        let stamp = archiveTimestampFormatter.string(from: payload.manifest.createdAt)
        let archived = archiveDirectory(in: container).appendingPathComponent(stamp, isDirectory: true)
        try? copyDirectoryCoordinated(
            source: latestDirectory(in: container),
            destination: archived,
            fileManager: fileManager
        )

        trimArchives(in: container, fileManager: fileManager)

        return payload.manifest
    }

    /// Deletes the oldest archived snapshots beyond `retentionCount`.
    /// Best-effort: a failure to prune must not fail the backup itself.
    private static func trimArchives(in container: URL, fileManager: FileManager) {
        let directories = archivedBackupDirectories(in: container, fileManager: fileManager)
        guard directories.count > retentionCount else { return }

        // `archivedBackupDirectories` returns newest-first, so drop the tail.
        for stale in directories.dropFirst(retentionCount) {
            do {
                try removeItemCoordinated(at: stale, fileManager: fileManager)
                logBackup.info("Pruned old backup \(stale.lastPathComponent, privacy: .public)")
            } catch {
                logBackup.error("Failed to prune \(stale.lastPathComponent, privacy: .public): \(error.localizedDescription)")
            }
        }
    }

    /// Archived snapshot directories, newest-first by directory name. Names are
    /// a sortable UTC timestamp, so lexical ordering is chronological.
    private static func archivedBackupDirectories(in container: URL, fileManager: FileManager) -> [URL] {
        let archive = archiveDirectory(in: container)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: archive,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return entries
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private static func readManifest(in directory: URL, fileManager: FileManager) -> BackupManifest? {
        let url = directory.appendingPathComponent(manifestFilename)
        guard fileManager.fileExists(atPath: url.path),
              let data = try? coordinatedRead(at: url) else {
            return nil
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(BackupManifest.self, from: data)
    }

    // MARK: - Coordinated file access
    //
    // Every read/write below goes through NSFileCoordinator. This is mandatory
    // for ubiquitous containers — uncoordinated access races the sync daemon
    // and can corrupt files or lose updates.

    private static func coordinatedRead(at url: URL) throws -> Data {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var readError: Error?
        var result: Data?

        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { actualURL in
            do {
                result = try Data(contentsOf: actualURL)
            } catch {
                readError = error
            }
        }

        if let coordinationError { throw coordinationError }
        if let readError { throw readError }
        guard let result else { throw ICloudBackupError.manifestUnreadable }
        return result
    }

    private static func createDirectoryCoordinated(at url: URL, fileManager: FileManager) throws {
        guard !fileManager.fileExists(atPath: url.path) else { return }

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var writeError: Error?

        coordinator.coordinate(writingItemAt: url, options: [], error: &coordinationError) { actualURL in
            do {
                try fileManager.createDirectory(at: actualURL, withIntermediateDirectories: true)
            } catch {
                writeError = error
            }
        }

        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }

    private static func replaceDirectoryCoordinated(
        source: URL,
        destination: URL,
        fileManager: FileManager
    ) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var writeError: Error?

        coordinator.coordinate(
            writingItemAt: destination,
            options: .forReplacing,
            error: &coordinationError
        ) { actualURL in
            do {
                if fileManager.fileExists(atPath: actualURL.path) {
                    try fileManager.removeItem(at: actualURL)
                }
                try fileManager.createDirectory(
                    at: actualURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try fileManager.copyItem(at: source, to: actualURL)
            } catch {
                writeError = error
            }
        }

        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }

    private static func copyDirectoryCoordinated(
        source: URL,
        destination: URL,
        fileManager: FileManager
    ) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var writeError: Error?

        coordinator.coordinate(
            writingItemAt: destination,
            options: .forReplacing,
            error: &coordinationError
        ) { actualURL in
            do {
                if fileManager.fileExists(atPath: actualURL.path) {
                    try fileManager.removeItem(at: actualURL)
                }
                try fileManager.copyItem(at: source, to: actualURL)
            } catch {
                writeError = error
            }
        }

        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }

    private static func removeItemCoordinated(at url: URL, fileManager: FileManager) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var deleteError: Error?

        coordinator.coordinate(
            writingItemAt: url,
            options: .forDeleting,
            error: &coordinationError
        ) { actualURL in
            do {
                try fileManager.removeItem(at: actualURL)
            } catch {
                deleteError = error
            }
        }

        if let coordinationError { throw coordinationError }
        if let deleteError { throw deleteError }
    }

    // MARK: - Helpers

    static func sha256Hex(of data: Data) -> String {
        ChecksumHelper.sha256Hex(of: data)
    }

    /// UTC, lexically sortable, filesystem-safe. Sorting archive directories by
    /// name must equal sorting them by date.
    static let archiveTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HHmmss'Z'"
        return formatter
    }()
}

// MARK: - Payload construction

struct BackupPayload {
    let libraryData: Data
    let opmlData: Data
    let manifest: BackupManifest
}

/// Builds the backup payload from the existing export pipeline. Kept separate
/// from the file-writing concerns so it can be tested without any filesystem.
enum BackupPayloadBuilder {

    static func build() async throws -> BackupPayload {
        let export = try await DataExportService.buildExportForBackup()

        let hasContent = (export.audiobooks?.isEmpty == false)
            || (export.podcasts?.isEmpty == false)
            || (export.playlists?.isEmpty == false)
        guard hasContent else { throw ICloudBackupError.emptyLibrary }

        return try makePayload(from: export)
    }

    /// Pure transform from an export to on-disk bytes. Exposed for tests.
    static func makePayload(from export: AudaraExport) throws -> BackupPayload {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = ExportSchema.jsonEncodingFormatting

        // Mirror DataExportService's checksum discipline: hash the payload with
        // a nil checksum field, then re-encode carrying the result.
        var withoutChecksum = export
        withoutChecksum.checksum = nil
        let checksum = ChecksumHelper.sha256Hex(of: try encoder.encode(withoutChecksum))

        var finalExport = withoutChecksum
        finalExport.checksum = checksum
        let libraryData = try encoder.encode(finalExport)

        let podcasts = export.podcasts ?? []
        let opmlData = OPMLWriter.makeOPMLData(podcasts: podcasts, dateCreated: export.exportDate)

        let manifest = BackupManifest(
            schemaVersion: export.schemaVersion,
            createdAt: export.exportDate,
            appVersion: export.appVersion,
            deviceName: deviceName,
            // The manifest records the checksum of the bytes actually written,
            // so verification on restore is over the real file contents.
            libraryChecksum: ChecksumHelper.sha256Hex(of: libraryData),
            audiobookCount: export.audiobooks?.count ?? 0,
            podcastCount: podcasts.count,
            episodeCount: podcasts.reduce(0) { $0 + $1.episodes.count },
            playlistCount: export.playlists?.count ?? 0
        )

        return BackupPayload(libraryData: libraryData, opmlData: opmlData, manifest: manifest)
    }

    private static var deviceName: String {
        #if canImport(UIKit)
        return UIDevice.current.name
        #else
        return "Unknown Device"
        #endif
    }
}

// MARK: - Test hook

/// Narrow seam for exercising the publish/retention path against a local
/// directory. `performBackup` reaches into Core Data for its payload, which
/// makes the file-handling logic awkward to test directly; this lets tests
/// supply a payload and assert on the resulting on-disk layout.
enum ICloudBackupServiceTestHook {
    @discardableResult
    static func publish(
        payload: BackupPayload,
        to container: URL,
        fileManager: FileManager = .default
    ) throws -> BackupManifest {
        try ICloudBackupService.publishForTesting(
            payload: payload,
            to: container,
            fileManager: fileManager
        )
    }
}
