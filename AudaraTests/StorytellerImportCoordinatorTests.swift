import XCTest
import CoreData
@testable import Audara

/// ST-04: end-to-end import through the coordinator with a fake server and downloader.
@MainActor
final class StorytellerImportCoordinatorTests: XCTestCase {

    typealias Stub = StorytellerAPIClientTests.StubTransport

    final class FakeDownloader: StorytellerPackageDownloading {
        var package: Data?
        var error: Error?
        var remoteFilename: String? = "package.zip"
        var mimeType: String? = "application/audiobook+zip"
        private(set) var requests: [URLRequest] = []
        private(set) var cellularFlags: [Bool] = []

        func download(_ request: URLRequest, jobID: String, to destination: URL, allowsCellular: Bool,
                      progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> StorytellerDownloadedFile {
            requests.append(request)
            cellularFlags.append(allowsCellular)
            if let error { throw error }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fileURL: URL
            if request.url?.query == "format=audiobook", let remoteFilename {
                fileURL = destination.deletingPathExtension().appendingPathExtension((remoteFilename as NSString).pathExtension)
            } else {
                fileURL = destination
            }
            try XCTUnwrap(package).write(to: fileURL)
            progress(1, 1)
            return StorytellerDownloadedFile(url: fileURL, remoteFilename: remoteFilename, mimeType: mimeType)
        }
    }

    private var persistence: PersistenceController!
    private var context: NSManagedObjectContext!
    private var store: StorytellerAccountStore!
    private var transport: Stub!
    private var downloader: FakeDownloader!
    private var coordinator: StorytellerImportCoordinator!
    private var createdDirectories: [URL] = []

    private let bookID = "fbd23ed5-1a8d-4830-b924-057fd92a8f25"

    override func setUp() async throws {
        persistence = PersistenceController(inMemory: true)
        context = persistence.viewContext
        let defaults = UserDefaults(suiteName: "StorytellerImport-\(UUID().uuidString)")!
        store = StorytellerAccountStore(defaults: defaults, secrets: StorytellerAPIClientTests.MemorySecrets())
        try store.save(StorytellerAccount(connectionID: "conn-1", serverURL: "http://192.168.1.50:8001", userID: "user-a",
                                          username: "rob", serverVersion: "3.0.0-beta.40", addedAt: Date(), lastSignedInAt: Date()),
                       password: "pw", token: "tok")
        store.bumpGeneration()
        transport = Stub()
        downloader = FakeDownloader()
        let connection = StorytellerConnectionService(store: store, transport: transport)
        coordinator = StorytellerImportCoordinator(context: context, accounts: store, connection: connection, downloads: downloader)
    }

    override func tearDown() async throws {
        let books = (try? context.fetch(Audiobook.fetchRequest())) ?? []
        for book in books {
            if let id = book.id {
                try? FileManager.default.removeItem(at: StorageService.shared.audiobooksDir().appendingPathComponent(id.uuidString))
            }
        }
        coordinator = nil
        context = nil
        persistence = nil
    }

    // MARK: - Fixtures

    /// A valid PCM WAV of the given length (8 kHz mono, silence).
    static func wav(seconds: Double) -> Data {
        let rate = 8000, samples = Int(Double(rate) * seconds)
        var d = Data()
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + samples * 2); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(samples * 2); d.append(Data(count: samples * 2))
        return d
    }

    private func package(tracks: [(String, Double)], chapters: [[String: Any]]) throws -> Data {
        let manifest: [String: Any] = [
            "metadata": ["title": "Mark Twain Audio Collection (Disc 1)", "author": ["Mark Twain", "Narrator Guest"]],
            "readingOrder": tracks.map { ["href": $0.0, "type": "audio/wav", "duration": $0.1] },
            "resources": [],
            "toc": chapters
        ]
        var files: [(String, Data)] = [("manifest.json", try JSONSerialization.data(withJSONObject: manifest))]
        files += tracks.map { ($0.0, Self.wav(seconds: $0.1)) }
        return try StorytellerPositionMapperTests.makeZip(files)
    }

    private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private func bookJSON(status: String = "Downloads", position: [String: Any]? = nil, fileCount: Int = 2) -> [String: Any] {
        var book: [String: Any] = [
            "uuid": bookID, "title": "Mark Twain Audio Collection (Disc 1)",
            "status": ["uuid": "s-\(status)", "name": status],
            "audiobook": ["uuid": "a1", "missing": false, "fingerprint": "d:\(fileCount):100:1", "duration": 3.0, "fileSize": 100]
        ]
        if let position { book["position"] = position }
        return book
    }

    private func catalogBook() throws -> StorytellerBook {
        try JSONDecoder().decode(StorytellerBook.self, from: json(bookJSON()))
    }

    private func stubStatuses() {
        transport.on(path: "/api/v2/statuses", body: json([
            ["uuid": "reading-uuid", "name": "Reading", "label": "Reading"],
            ["uuid": "read-uuid", "name": "Read", "label": "Read"]
        ]))
    }

    // MARK: - Tests

    func testImportCommitsBookLinkChaptersPositionAndReading() async throws {
        downloader.package = try package(
            tracks: [("01 - Ambition.wav", 1.0), ("02 - Education.wav", 2.0)],
            chapters: [["href": "01 - Ambition.wav#t=0", "title": "The Boys' Ambition"],
                       ["href": "02 - Education.wav#t=0", "title": "Completing My Education"],
                       ["href": "02 - Education.wav#t=1", "title": "Second half"]])
        let position: [String: Any] = [
            "locator": ["href": "02 - Education.wav", "type": "audio/wav", "locations": ["fragments": ["t=0.5"], "totalProgression": 0.5]],
            "timestamp": 1_790_264_527_631
        ]
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON(position: position)))
        transport.on(path: "/listen/manifest.json", status: 404)

        let phase = await coordinator.runImport(try catalogBook(), allowsCellular: false)

        guard case .committed(let audiobookID) = phase else { return XCTFail("unexpected \(phase)") }
        let books = try context.fetch(Audiobook.fetchRequest())
        XCTAssertEqual(books.count, 1)
        let book = try XCTUnwrap(books.first)
        XCTAssertEqual(book.id, audiobookID)
        XCTAssertEqual(book.title, "Mark Twain Audio Collection (Disc 1)")
        XCTAssertEqual(book.author, "Mark Twain, Narrator Guest")
        XCTAssertEqual(book.sortedSourceParts.count, 2)
        XCTAssertEqual(book.duration, 3.0, accuracy: 0.05)
        XCTAssertEqual(book.currentTime, 1.5, accuracy: 0.05)
        XCTAssertEqual(book.lastPlayedDate?.timeIntervalSince1970 ?? 0, 1_790_264_527.631, accuracy: 0.001)
        XCTAssertEqual(book.storedChapters.map(\.title), ["The Boys' Ambition", "Completing My Education", "Second half"])
        XCTAssertEqual(book.storedChapters.last?.startTime ?? 0, 2.0, accuracy: 0.05)

        let link = try XCTUnwrap(book.externalLink)
        XCTAssertEqual(link.remoteBookID, bookID)
        XCTAssertEqual(link.remoteAccountID, "user-a")
        XCTAssertEqual(link.lastAcknowledgedRemoteTimestampMs, 1_790_264_527_631)
        let map = try JSONDecoder().decode(StorytellerTrackMap.self, from: try XCTUnwrap(link.trackMapData))
        XCTAssertEqual(map.tracks.map(\.href), ["01 - Ambition.wav", "02 - Education.wav"])

        let pending = try ExternalLinkRepository(context: context).deliverableMutations(accountGeneration: store.accountGeneration)
        XCTAssertEqual(pending.map(\.intent), ["reading"])
        XCTAssertEqual(downloader.requests.first?.url?.query, "format=audiobook-rpf")
        XCTAssertEqual(downloader.cellularFlags, [false])
        XCTAssertEqual(try context.count(for: ExternalImportJob.fetchRequest()), 1)
        XCTAssertEqual(try context.fetch(ExternalImportJob.fetchRequest()).first?.state, "committed")
    }

    func testSingleFileImportsOriginalAudioInsteadOfExpectingZip() async throws {
        downloader.package = Self.wav(seconds: 3)
        downloader.remoteFilename = "Original recording.wav"
        downloader.mimeType = "audio/wav"
        let detail = bookJSON(fileCount: 1)
        transport.on(path: "/api/v2/books/\(bookID)", body: json(detail))
        transport.on(path: "/listen/manifest.json", status: 404)
        let book = try JSONDecoder().decode(StorytellerBook.self, from: json(detail))

        guard case .committed = await coordinator.runImport(book, allowsCellular: true) else {
            return XCTFail("single-file import failed")
        }
        XCTAssertEqual(downloader.requests.first?.url?.query, "format=audiobook")
        let imported = try XCTUnwrap(try context.fetch(Audiobook.fetchRequest()).first)
        XCTAssertEqual(imported.duration, 3, accuracy: 0.05)
        let map = try JSONDecoder().decode(StorytellerTrackMap.self, from: try XCTUnwrap(imported.externalLink?.trackMapData))
        XCTAssertEqual(map.tracks.map(\.href), ["Original recording.wav"])
    }

    func testReadingStatusIsDeliveredAndAcknowledged() async throws {
        downloader.package = try package(tracks: [("a.wav", 1.0)], chapters: [])
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON()))
        transport.on(path: "/listen/manifest.json", status: 404)
        _ = await coordinator.runImport(try catalogBook(), allowsCellular: true)

        stubStatuses()
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON(status: "Downloads")))
        transport.on("PUT", path: "/api/v2/books/\(bookID)/status", status: 204)
        await coordinator.deliverPendingStatuses()

        let put = try XCTUnwrap(transport.requests.first { $0.httpMethod == "PUT" })
        XCTAssertEqual(try JSONSerialization.jsonObject(with: try XCTUnwrap(put.httpBody)) as? [String: String], ["status": "reading-uuid"])
        XCTAssertEqual(try context.count(for: ExternalSyncMutation.fetchRequest()), 0)
    }

    func testReadingIsSkippedWhenServerAlreadyReading() async throws {
        downloader.package = try package(tracks: [("a.wav", 1.0)], chapters: [])
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON()))
        transport.on(path: "/listen/manifest.json", status: 404)
        _ = await coordinator.runImport(try catalogBook(), allowsCellular: true)

        stubStatuses()
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON(status: "Reading")))
        await coordinator.deliverPendingStatuses()

        XCTAssertNil(transport.requests.first { $0.httpMethod == "PUT" })
        XCTAssertEqual(try context.count(for: ExternalSyncMutation.fetchRequest()), 0)
    }

    func testSecondImportFindsExistingBook() async throws {
        downloader.package = try package(tracks: [("a.wav", 1.0)], chapters: [])
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON()))
        transport.on(path: "/listen/manifest.json", status: 404)
        guard case .committed(let id) = await coordinator.runImport(try catalogBook(), allowsCellular: true) else { return XCTFail() }

        let again = await coordinator.runImport(try catalogBook(), allowsCellular: true)
        XCTAssertEqual(again, .alreadyInLibrary(audiobookID: id))
        XCTAssertEqual(downloader.requests.count, 1)
        XCTAssertEqual(coordinator.linkedAudiobookID(forRemoteBook: bookID), id)
    }

    func testFinishedBookStaysFinishedAndQueuesNoReading() async throws {
        downloader.package = try package(tracks: [("a.wav", 1.0)], chapters: [])
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON(status: "Read")))
        transport.on(path: "/listen/manifest.json", status: 404)
        _ = await coordinator.runImport(try catalogBook(), allowsCellular: true)

        let book = try XCTUnwrap(try context.fetch(Audiobook.fetchRequest()).first)
        XCTAssertTrue(book.isCompleted)
        XCTAssertEqual(try context.count(for: ExternalSyncMutation.fetchRequest()), 0)
    }

    func testCorruptDownloadLeavesNoBookAndFailsJob() async throws {
        var zip = try package(tracks: [("a.wav", 1.0)], chapters: [])
        zip[zip.count / 2] ^= 0xFF
        downloader.package = zip
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON()))
        transport.on(path: "/listen/manifest.json", status: 404)

        let phase = await coordinator.runImport(try catalogBook(), allowsCellular: true)

        guard case .failed = phase else { return XCTFail("unexpected \(phase)") }
        XCTAssertEqual(try context.count(for: Audiobook.fetchRequest()), 0)
        XCTAssertEqual(try context.count(for: ExternalBookLink.fetchRequest()), 0)
        XCTAssertEqual(try context.fetch(ExternalImportJob.fetchRequest()).first?.state, "failed")
    }

    func testDownloadFailureLeavesNoBook() async throws {
        downloader.error = StorytellerDownloadError.transport(.networkConnectionLost)
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON()))
        transport.on(path: "/listen/manifest.json", status: 404)

        let phase = await coordinator.runImport(try catalogBook(), allowsCellular: true)

        XCTAssertEqual(phase, .failed("The download was interrupted. Check your connection and try again."))
        XCTAssertEqual(try context.count(for: Audiobook.fetchRequest()), 0)
    }

    func testEbookOnlyBookIsRejectedWithoutDownloading() async throws {
        let ebookOnly = try JSONDecoder().decode(StorytellerBook.self, from: json(["uuid": "e1", "title": "Regime Change", "ebook": ["uuid": "x"]]))
        let phase = await coordinator.runImport(ebookOnly, allowsCellular: true)
        XCTAssertEqual(phase, .failed(StorytellerImportError.notImportable.userMessage))
        XCTAssertTrue(downloader.requests.isEmpty)
    }

    func testLaunchReconciliationFailsInterruptedJobs() throws {
        let repository = ExternalLinkRepository(context: context)
        let identity = ExternalBookIdentity(provider: .storyteller, connectionID: "conn-1", remoteAccountID: "user-a", remoteBookID: bookID)
        let job = repository.createImportJob(for: identity, accountGeneration: 1, representation: "audiobook-rpf")
        repository.update(job, state: .downloading)
        try context.save()

        coordinator.reconcileAtLaunch()

        XCTAssertEqual(job.state, "failed")
        XCTAssertNil(try repository.activeImportJob(for: identity))
    }

    // MARK: - Covers

    private static func coverImage(width: CGFloat = 40, height: CGFloat = 60) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
            .image { ctx in UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
            .pngData()!
    }

    func testImportWithoutPackageCoverUsesServerCover() async throws {
        downloader.package = try package(tracks: [("a.wav", 1.0)], chapters: [])
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON()))
        transport.on(path: "/listen/manifest.json", status: 404)
        transport.on(path: "/api/v2/books/\(bookID)/cover", status: 404)
        transport.on(path: "/api/v2/books/\(bookID)/cover", body: Self.coverImage(), headers: ["Content-Type": "image/png"])

        guard case .committed = await coordinator.runImport(try catalogBook(), allowsCellular: true) else {
            return XCTFail("import failed")
        }
        let book = try XCTUnwrap(try context.fetch(Audiobook.fetchRequest()).first)
        let artwork = try XCTUnwrap(book.artwork)
        XCTAssertFalse(PlaceholderArtworkGenerator.isPlaceholder(artwork, title: book.title, author: book.author))
        let image = try XCTUnwrap(UIImage(data: artwork))
        XCTAssertEqual(image.size.width * image.scale, 40)
        XCTAssertEqual(image.size.height * image.scale, 60)
        let coverRequest = try XCTUnwrap(transport.requests.first { $0.url?.path.hasSuffix("/cover") == true })
        XCTAssertFalse(coverRequest.url?.query?.contains("w=") ?? false, "import asks for the full-size cover")
    }

    func testLibraryArtworkBoundsLargeCovers() throws {
        let data = try XCTUnwrap(StorytellerImportCoordinator.libraryArtwork(from: Self.coverImage(width: 2400, height: 3600)))
        let image = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(image.size.width * image.scale, 800)
        XCTAssertEqual(image.size.height * image.scale, 1200)
        XCTAssertNil(StorytellerImportCoordinator.libraryArtwork(from: Data("not an image".utf8)))
    }

    func testRepairReplacesPlaceholderButKeepsRealArt() async throws {
        downloader.package = try package(tracks: [("a.wav", 1.0)], chapters: [])
        transport.on(path: "/api/v2/books/\(bookID)", body: json(bookJSON()))
        transport.on(path: "/listen/manifest.json", status: 404)
        guard case .committed = await coordinator.runImport(try catalogBook(), allowsCellular: true) else {
            return XCTFail("import failed")
        }
        let book = try XCTUnwrap(try context.fetch(Audiobook.fetchRequest()).first)
        XCTAssertTrue(PlaceholderArtworkGenerator.isPlaceholder(try XCTUnwrap(book.artwork), title: book.title, author: book.author))

        let bridge = StorytellerProgressBridge(context: context, accounts: store,
                                               connection: StorytellerConnectionService(store: store, transport: transport))
        transport.on(path: "/api/v2/books/\(bookID)/cover", body: Self.coverImage(), headers: ["Content-Type": "image/png"])
        await bridge.repairPlaceholderCovers()
        let repaired = try XCTUnwrap(book.artwork)
        XCTAssertFalse(PlaceholderArtworkGenerator.isPlaceholder(repaired, title: book.title, author: book.author))

        // Real art is never refetched.
        let coverRequests = { self.transport.requests.filter { $0.url?.path.hasSuffix("/cover") == true }.count }
        let before = coverRequests()
        await bridge.repairPlaceholderCovers()
        XCTAssertEqual(coverRequests(), before)
        XCTAssertEqual(book.artwork, repaired)
    }
}
