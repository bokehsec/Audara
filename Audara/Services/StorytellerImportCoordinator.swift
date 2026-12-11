//
//  StorytellerImportCoordinator.swift
//  Audara
//
//  ST-04: imports one selected Storyteller book as an ordinary local audiobook.
//  selected → downloading → verifying → importing → committed, with a persistent job
//  journal. The book, its link, track map, chapters, initial position and the pending
//  Reading status are committed in one Core Data save; nothing playable appears before.
//
//  Download representation: `audiobook-rpf` (ZIP of the original files plus a Readium
//  manifest). Its readingOrder hrefs are exactly what Storyteller's mobile app writes in
//  audio locators, so the manifest is the canonical track list (ST-00 decision).
//

import CoreData
import Foundation
import os
import UIKit

// MARK: - Package manifest

struct StorytellerPackageManifest: Decodable {
    struct Metadata: Decodable {
        let title: String?
        let author: StringList?
        let narrator: StringList?
        let description: String?
    }

    struct Link: Decodable {
        let href: String
        let type: String?
        let title: String?
        let duration: Double?
        let rel: StringList?
    }

    let metadata: Metadata?
    let readingOrder: [Link]
    let resources: [Link]?
    let toc: [Link]?

    /// Chapters as (title, file href, offset seconds) from `toc` hrefs like `file.mp3#t=12.5`.
    var chapters: [(title: String, href: String, offset: Double)] {
        (toc ?? []).compactMap { link in
            let parts = link.href.split(separator: "#", maxSplits: 1).map(String.init)
            var offset = 0.0
            if parts.count == 2, parts[1].hasPrefix("t=") { offset = Double(parts[1].dropFirst(2)) ?? 0 }
            return (link.title ?? "", parts[0], offset)
        }
    }
}

/// Decodes a JSON string or array of strings (Readium contributors can be either).
struct StringList: Decodable {
    let values: [String]
    var joined: String? { values.isEmpty ? nil : values.joined(separator: ", ") }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let single = try? container.decode(String.self) {
            values = [single]
        } else if let many = try? container.decode([String].self) {
            values = many
        } else if let objects = try? container.decode([[String: String]].self) {
            values = objects.compactMap { $0["name"] }
        } else {
            values = []
        }
    }
}

// MARK: - Coordinator

enum StorytellerImportPhase: Equatable {
    case preparing
    case downloading(fraction: Double?)
    case verifying
    case importing
    case committed(audiobookID: UUID)
    case alreadyInLibrary(audiobookID: UUID)
    case failed(String)
    case cancelled

    var isActive: Bool {
        switch self {
        case .preparing, .downloading, .verifying, .importing: return true
        default: return false
        }
    }
}

enum StorytellerImportError: Error, Equatable {
    case notConnected
    case notImportable
    case packageInvalid(String)
    case unsupportedAudio(String)
    case saveFailed

    var userMessage: String {
        switch self {
        case .notConnected: return "Connect to Storyteller in Settings first."
        case .notImportable: return "This book has no audiobook to download."
        case .packageInvalid: return "The download was incomplete or damaged. Try again."
        case .unsupportedAudio(let ext): return "Audara can't play .\(ext) files."
        case .saveFailed: return "Audara couldn't add the book to your library."
        }
    }
}

/// A book the user chose to add that is not yet in the library. Shown as a placeholder row
/// in Audiobooks until it commits, is cancelled, or the user dismisses a failure.
struct StorytellerPendingImport: Codable, Equatable, Identifiable {
    let bookID: String
    let title: String
    let author: String?
    let allowsCellular: Bool

    var id: String { bookID }
}

@MainActor
final class StorytellerImportCoordinator: ObservableObject {
    static let shared = StorytellerImportCoordinator()

    @Published private(set) var phases: [String: StorytellerImportPhase] = [:]
    /// Newest first. Persisted so an interrupted import still shows (with Retry) after relaunch.
    @Published private(set) var pendingImports: [StorytellerPendingImport] = []

    private let logger = Logger(subsystem: "com.audara.app", category: "storyteller-import")
    private let context: NSManagedObjectContext
    private let accounts: StorytellerAccountStore
    private let connection: StorytellerConnectionService
    private let downloads: StorytellerPackageDownloading
    private let importService: AudiobookImportService
    private let deliverer: StorytellerSyncDeliverer
    private var running: [String: Task<Void, Never>] = [:]
    private let defaults: UserDefaults
    static let pendingImportsKey = "storytellerPendingImports"

    init(
        context: NSManagedObjectContext = PersistenceController.shared.viewContext,
        accounts: StorytellerAccountStore = .shared,
        connection: StorytellerConnectionService = StorytellerConnectionService(),
        downloads: StorytellerPackageDownloading = StorytellerDownloadManager.shared,
        importService: AudiobookImportService? = nil,
        deliverer: StorytellerSyncDeliverer? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        self.context = context
        self.accounts = accounts
        self.connection = connection
        self.downloads = downloads
        self.importService = importService ?? AudiobookImportService(viewContext: context)
        self.deliverer = deliverer ?? StorytellerSyncDeliverer(context: context, accounts: accounts, connection: connection)
        restorePendingImports()
    }

    static var stagingRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StorytellerImports", isDirectory: true)
    }

    /// The local audiobook already linked to `bookID` for the connected account, if any.
    func linkedAudiobookID(forRemoteBook bookID: String) -> UUID? {
        guard let identity = identity(for: bookID) else { return nil }
        return (try? ExternalLinkRepository(context: context).link(for: identity))?.audiobook?.id
    }

    /// One fetch for picker grouping; looking up each catalog row separately gets slow
    /// for libraries with thousands of books.
    func linkedRemoteBookIDs() -> Set<String> {
        guard let account = accounts.account else { return [] }
        let request = ExternalBookLink.fetchRequest()
        request.predicate = NSPredicate(format: "provider == %@ AND connectionID == %@ AND remoteAccountID == %@ AND audiobook != nil",
                                        ExternalProvider.storyteller.rawValue, account.connectionID, account.userID)
        let links = (try? context.fetch(request)) ?? []
        return Set(links.compactMap(\.remoteBookID))
    }

    func deliverPendingStatuses() async {
        await deliverer.deliverPending()
    }

    /// Starts importing `book`; repeated calls while running are ignored.
    func startImport(_ book: StorytellerBook, allowsCellular: Bool) {
        guard running[book.uuid] == nil else { return }
        phases[book.uuid] = .preparing
        let entry = StorytellerPendingImport(bookID: book.uuid, title: book.displayTitle,
                                             author: book.authorLine, allowsCellular: allowsCellular)
        pendingImports.removeAll { $0.bookID == book.uuid }
        pendingImports.insert(entry, at: 0)
        savePendingImports()
        logger.info("Starting Storyteller import for \(book.uuid, privacy: .public)")
        running[book.uuid] = Task { [weak self] in
            guard let self else { return }
            let phase = await self.runImport(book, allowsCellular: allowsCellular)
            self.finish(book.uuid, with: phase)
        }
    }

    func cancelImport(bookID: String) {
        if let task = running[bookID] {
            task.cancel()
        } else {
            dismissPendingImport(bookID: bookID)
        }
    }

    /// Retries a failed or interrupted placeholder with fresh book details from the server.
    func retryPendingImport(bookID: String) {
        guard running[bookID] == nil, let entry = pendingImports.first(where: { $0.bookID == bookID }) else { return }
        phases[bookID] = .preparing
        running[bookID] = Task { [weak self] in
            guard let self else { return }
            do {
                let book = try await self.connection.makeClient().book(id: bookID)
                self.running[bookID] = nil
                self.startImport(book, allowsCellular: entry.allowsCellular)
            } catch {
                self.finish(bookID, with: Task.isCancelled ? .cancelled : .failed(Self.message(for: error)))
            }
        }
    }

    /// Removes a failed placeholder the user no longer wants.
    func dismissPendingImport(bookID: String) {
        guard running[bookID] == nil else { return }
        pendingImports.removeAll { $0.bookID == bookID }
        if phases[bookID]?.isActive == false { phases[bookID] = nil }
        savePendingImports()
    }

    private func finish(_ bookID: String, with phase: StorytellerImportPhase) {
        phases[bookID] = phase
        running[bookID] = nil
        switch phase {
        case .failed:
            break  // keep the placeholder so the user can retry or dismiss it
        default:
            pendingImports.removeAll { $0.bookID == bookID }
            savePendingImports()
        }
    }

    private func savePendingImports() {
        if pendingImports.isEmpty {
            defaults.removeObject(forKey: Self.pendingImportsKey)
        } else if let data = try? JSONEncoder().encode(pendingImports) {
            defaults.set(data, forKey: Self.pendingImportsKey)
        }
    }

    /// Downloads do not resume across launches, so restored placeholders start as interrupted.
    private func restorePendingImports() {
        guard let data = defaults.data(forKey: Self.pendingImportsKey),
              let restored = try? JSONDecoder().decode([StorytellerPendingImport].self, from: data) else { return }
        pendingImports = restored
        for entry in restored {
            phases[entry.bookID] = .failed("The download was interrupted. Tap to try again.")
        }
    }

    // MARK: - Pipeline

    func runImport(_ book: StorytellerBook, allowsCellular: Bool) async -> StorytellerImportPhase {
        guard let account = accounts.account, let identity = identity(for: book.uuid) else {
            return .failed(StorytellerImportError.notConnected.userMessage)
        }
        let repository = ExternalLinkRepository(context: context)
        if let existing = try? repository.link(for: identity), let id = existing.audiobook?.id {
            return .alreadyInLibrary(audiobookID: id)
        }
        guard book.eligibility.isImportable else { return .failed(StorytellerImportError.notImportable.userMessage) }

        let generation = accounts.accountGeneration
        let job: ExternalImportJob
        do {
            job = try repository.activeImportJob(for: identity)
                ?? repository.createImportJob(for: identity, accountGeneration: generation, representation: StorytellerDownloadFormat.audiobookPackage.rawValue)
            try context.save()
        } catch {
            return .failed(StorytellerImportError.saveFailed.userMessage)
        }
        let jobID = job.id?.uuidString ?? UUID().uuidString
        let staging = Self.stagingRoot.appendingPathComponent(jobID, isDirectory: true)
        job.stagingRelativePath = jobID
        defer { try? FileManager.default.removeItem(at: staging) }

        var prepared: AudiobookImportService.PreparedRemoteAudiobook?
        do {
            let client = try connection.makeClient()
            // Fresh detail: status, position and asset fingerprints may have changed.
            let detail = try await client.book(id: book.uuid)
            try Task.checkCancellation()
            let eligibility = detail.eligibility
            guard eligibility.isImportable else { throw StorytellerImportError.notImportable }

            // The web-player manifest is only needed to read its generated-track locators;
            // it can be slow, so fetch it alongside the download and tolerate failure.
            async let listenManifest = try? client.listenManifest(bookID: book.uuid)
            // Packages rarely carry a cover, so the server's cover is fetched alongside too.
            async let serverCover = try? client.cover(bookID: book.uuid, size: nil)

            repository.update(job, state: .downloading)
            try context.save()
            phases[book.uuid] = .downloading(fraction: 0)
            logger.info("Downloading Storyteller book \(book.uuid, privacy: .public)")
            let bookID = book.uuid
            let singleFile = detail.audiobook?.fileCount == 1
            let downloaded = try await downloads.download(
                client.downloadRequest(bookID: book.uuid, format: singleFile ? .audiobook : .audiobookPackage),
                jobID: jobID,
                to: staging.appendingPathComponent("package.zip"),
                allowsCellular: allowsCellular,
                progress: { written, expected in
                    let fraction = expected > 0 ? Double(written) / Double(expected) : nil
                    Task { @MainActor [weak self] in
                        if self?.phases[bookID]?.isActive == true { self?.phases[bookID] = .downloading(fraction: fraction) }
                    }
                }
            )
            try Task.checkCancellation()

            repository.update(job, state: .verifying)
            try context.save()
            phases[book.uuid] = .verifying
            logger.info("Verifying Storyteller book \(book.uuid, privacy: .public)")
            let package: ExtractedPackage
            if singleFile {
                guard let remoteFilename = downloaded.remoteFilename,
                      Self.supportedAudioExtensions.contains((remoteFilename as NSString).pathExtension.lowercased()) else {
                    throw StorytellerImportError.packageInvalid("missing audio filename")
                }
                package = ExtractedPackage(
                    manifest: .init(metadata: nil, readingOrder: [], resources: nil, toc: nil),
                    tracks: [.init(href: remoteFilename, type: downloaded.mimeType ?? "audio/mpeg",
                                   duration: detail.audiobook?.duration ?? 0, localURL: downloaded.url)],
                    cover: nil)
            } else {
                package = try await Self.extractPackage(at: downloaded.url, into: staging.appendingPathComponent("extracted"))
                try? FileManager.default.removeItem(at: downloaded.url)
            }

            let fingerprint = detail.audiobook?.fingerprint ?? ""
            let serverTracks = package.tracks.map { (href: $0.href, type: $0.type, duration: $0.duration) }
            let manifest = await listenManifest

            // Readaloud timing is placed on the server timeline, so it can be built before
            // local durations are known. Failure downgrades the book to download-only.
            var readaloud: StorytellerReadaloudIndex?
            var syncMode = ExternalSyncMode.full
            if eligibility == .readaloud {
                do {
                    let provisional = try StorytellerTrackMapBuilder.build(
                        fingerprint: fingerprint, packageTracks: serverTracks,
                        localDurations: serverTracks.map(\.duration),
                        packageChapters: package.manifest.chapters, listenManifest: nil)
                    let pars = try await StorytellerReadaloudIndexBuilder.fetchPars(client: client, bookID: book.uuid)
                    readaloud = try StorytellerReadaloudIndexBuilder.buildIndex(
                        pars: pars, map: provisional, fingerprint: detail.readaloud?.fingerprint ?? "")
                } catch {
                    logger.error("Readaloud timing unavailable for \(book.uuid, privacy: .public): \(String(describing: error), privacy: .public)")
                    syncMode = .downloadOnly
                }
            }
            try Task.checkCancellation()

            repository.update(job, state: .importing)
            phases[book.uuid] = .importing
            logger.info("Adding Storyteller book \(book.uuid, privacy: .public) to library")
            let metadata = package.manifest.metadata
            let fetchedCover = await serverCover
            let cover = package.cover ?? Self.libraryArtwork(from: fetchedCover)
            prepared = try await importService.prepareRemoteAudiobook(.init(
                title: metadata?.title ?? detail.displayTitle,
                author: metadata?.author?.joined ?? detail.authorLine,
                description: metadata?.description,
                artwork: cover,
                files: package.tracks.map(\.localURL)
            ))
            guard let prepared else { throw StorytellerImportError.saveFailed }
            let audiobook = prepared.audiobook

            var map = try StorytellerTrackMapBuilder.build(
                fingerprint: fingerprint, packageTracks: serverTracks,
                localDurations: prepared.localDurations,
                packageChapters: package.manifest.chapters, listenManifest: manifest)
            map.readaloud = readaloud
            let mapper = StorytellerPositionMapper(map: map)

            Self.insertChapters(map: map, mapper: mapper, audiobook: audiobook, context: context)

            let link = try repository.findOrCreateLink(for: identity, audiobook: audiobook, remoteTitle: detail.title, syncMode: syncMode)
            link.trackMapVersion = Int32(map.version)
            link.trackMapFingerprint = fingerprint + (readaloud.map { "|" + $0.fingerprint } ?? "")
            link.trackMapData = try JSONEncoder().encode(map)

            // Initial resume: the server's position, with its original time; never echoed back.
            if let position = detail.position, let seconds = mapper.localSeconds(for: position.locator).seconds,
               seconds > 1, seconds < audiobook.duration - 1 {
                audiobook.currentTime = seconds
                audiobook.lastPlayedDate = Date(timeIntervalSince1970: Double(position.timestamp) / 1000)
                link.lastAcknowledgedRemoteTimestampMs = position.timestamp
            }

            // Reading on import, except for books already finished on the server.
            if detail.status?.name == StorytellerStatus.readName {
                audiobook.isCompleted = true
            } else if detail.status?.name != StorytellerStatus.readingName {
                try repository.enqueue(.init(channel: .status, intent: .reading, occurredAt: Date()),
                                       for: audiobook, accountGeneration: generation)
            }

            job.audiobookID = audiobook.id
            repository.update(job, state: .committed)
            do {
                try context.save()
            } catch {
                throw StorytellerImportError.saveFailed
            }
            if let seconds = audiobook.lastPlayedDate?.timeIntervalSince1970, let id = audiobook.id {
                WatchConnectivityManager.recordAudiobookProgressTimestamp(for: id, at: seconds)
            }
            logger.info("Imported Storyteller book \(book.uuid, privacy: .public) for account \(account.userID, privacy: .public)")
            Task { await self.deliverer.deliverPending() }
            return .committed(audiobookID: audiobook.id ?? UUID())
        } catch {
            context.rollback()
            if let directory = prepared?.storageDirectory { try? FileManager.default.removeItem(at: directory) }
            let cancelled = error is CancellationError || (error as? StorytellerDownloadError) == .cancelled
            if let job = try? repository.activeImportJob(for: identity) {
                repository.update(job, state: cancelled ? .cancelled : .failed, error: String(describing: error))
                try? context.save()
            }
            if cancelled { return .cancelled }
            logger.error("Storyteller import failed for \(book.uuid, privacy: .public): \(String(describing: error), privacy: .public)")
            return .failed(Self.message(for: error))
        }
    }

    // MARK: - Launch reconciliation

    /// Jobs left unfinished by a crash or termination cannot be resumed in this milestone:
    /// mark them failed (the user can retry) and remove owned staging files only.
    func reconcileAtLaunch() {
        let repository = ExternalLinkRepository(context: context)
        let unfinished = (try? repository.unfinishedImportJobs()) ?? []
        for job in unfinished {
            repository.update(job, state: .failed, error: "Interrupted before it finished")
            if let relative = job.stagingRelativePath {
                try? FileManager.default.removeItem(at: Self.stagingRoot.appendingPathComponent(relative))
            }
        }
        try? repository.requeueInFlight()
        if context.hasChanges { try? context.save() }
    }

    // MARK: - Helpers

    private func identity(for bookID: String) -> ExternalBookIdentity? {
        guard let account = accounts.account else { return nil }
        return ExternalBookIdentity(provider: .storyteller, connectionID: account.connectionID,
                                    remoteAccountID: account.userID, remoteBookID: bookID)
    }

    static func message(for error: Error) -> String {
        if let error = error as? StorytellerImportError { return error.userMessage }
        if let error = error as? StorytellerDownloadError {
            switch error {
            case .http(let status) where status == 404: return "Storyteller couldn't find this book's audio."
            case .http: return "Storyteller couldn't send the book. Try again later."
            case .transport: return "The download was interrupted. Check your connection and try again."
            case .cancelled: return "Cancelled."
            case .missingFile: return "The download didn't finish. Try again."
            }
        }
        if let error = error as? StorytellerAPIError {
            switch error {
            case .unauthorized: return "Sign in to Storyteller again in Settings."
            case .forbidden: return "Your Storyteller account isn't allowed to download books."
            case .notFound: return "This book is no longer on your Storyteller server."
            default: return "Couldn't reach your Storyteller server. Try again."
            }
        }
        if let error = error as? StorytellerAccountError, error == .accountChanged {
            return "Your Storyteller account changed. Sign in again in Settings."
        }
        if error is ZipError { return StorytellerImportError.packageInvalid("").userMessage }
        if let error = error as? ImportError, case .unsupportedFileType(let ext) = error {
            return StorytellerImportError.unsupportedAudio(ext).userMessage
        }
        return "Something went wrong while adding the book."
    }

    private static func insertChapters(map: StorytellerTrackMap, mapper: StorytellerPositionMapper,
                                       audiobook: Audiobook, context: NSManagedObjectContext) {
        let starts = map.chapters.map { (title: $0.title, local: mapper.localFromServer($0.serverStart)) }
        // A chapter list that is just one entry per file adds nothing for single files.
        guard starts.count > 1 else { return }
        for (index, chapter) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1].local : audiobook.duration
            let row = Chapter(context: context)
            row.id = UUID()
            row.title = chapter.title.isEmpty ? "Chapter \(index + 1)" : chapter.title
            row.startTime = chapter.local
            row.duration = max(0, end - chapter.local)
            row.audiobook = audiobook
        }
    }

    struct ExtractedPackage {
        struct Track {
            let href: String
            let type: String
            let duration: Double
            let localURL: URL
        }
        let manifest: StorytellerPackageManifest
        let tracks: [Track]
        let cover: Data?
    }

    /// Server covers arrive as WebP at full size; store a bounded JPEG like other library artwork.
    nonisolated static func libraryArtwork(from data: Data?, maxDimension: CGFloat = 1200) -> Data? {
        guard let data, let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = min(1, maxDimension / max(image.size.width, image.size.height))
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format)
            .image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
            .jpegData(compressionQuality: 0.85)
    }

    private static let supportedAudioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "wav", "aiff", "flac", "ogg"]

    /// Verifies and extracts the package off the main actor. Every entry's CRC is checked.
    nonisolated static func extractPackage(at url: URL, into directory: URL) async throws -> ExtractedPackage {
        try await Task.detached(priority: .userInitiated) {
            let reader = try ZipFileReader(url: url)
            guard let manifestEntry = reader.entries.first(where: { $0.name == "manifest.json" }) else {
                throw StorytellerImportError.packageInvalid("missing manifest.json")
            }
            let manifest = try JSONDecoder().decode(StorytellerPackageManifest.self, from: reader.data(for: manifestEntry))
            guard !manifest.readingOrder.isEmpty else { throw StorytellerImportError.packageInvalid("empty readingOrder") }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            var tracks: [ExtractedPackage.Track] = []
            for (index, link) in manifest.readingOrder.enumerated() {
                let wanted = StorytellerPositionMapper.normalizedHref(link.href)
                guard let entry = reader.entries.first(where: { StorytellerPositionMapper.normalizedHref($0.name) == wanted }) else {
                    throw StorytellerImportError.packageInvalid("missing \(link.href)")
                }
                let safe = try ZipDirectory.safeRelativePath(entry)
                var ext = (safe as NSString).pathExtension.lowercased()
                if ext == "mp4" { ext = "m4a" }
                let stem = ((safe as NSString).lastPathComponent as NSString).deletingPathExtension
                let target = directory.appendingPathComponent(String(format: "%03d-%@.%@", index + 1, stem, ext))
                try reader.extract(entry, to: target)
                tracks.append(.init(href: link.href, type: link.type ?? "audio/mpeg", duration: link.duration ?? 0, localURL: target))
            }

            var cover: Data?
            if let coverLink = manifest.resources?.first(where: { $0.rel?.values.contains("cover") == true }),
               let entry = reader.entries.first(where: {
                   StorytellerPositionMapper.normalizedHref($0.name) == StorytellerPositionMapper.normalizedHref(coverLink.href)
               }) {
                cover = try? reader.data(for: entry, limit: 8 * 1_048_576)
            }
            return ExtractedPackage(manifest: manifest, tracks: tracks, cover: cover)
        }.value
    }
}
