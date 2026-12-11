import XCTest
import CoreData
@testable import Audara

/// ST-06 view-model behavior.
@MainActor
final class StorytellerViewModelTests: XCTestCase {

    typealias Stub = StorytellerAPIClientTests.StubTransport

    func testServerAddressNormalization() {
        XCTAssertEqual(StorytellerSettingsViewModel.normalizedServerURL("192.168.1.50:8001")?.absoluteString, "http://192.168.1.50:8001")
        XCTAssertEqual(StorytellerSettingsViewModel.normalizedServerURL(" storyteller.local ")?.absoluteString, "http://storyteller.local")
        XCTAssertEqual(StorytellerSettingsViewModel.normalizedServerURL("books.example.com/storyteller")?.absoluteString, "https://books.example.com/storyteller")
        XCTAssertEqual(StorytellerSettingsViewModel.normalizedServerURL("http://books.example.com")?.absoluteString, "http://books.example.com")
        XCTAssertNil(StorytellerSettingsViewModel.normalizedServerURL(""))
        XCTAssertNil(StorytellerSettingsViewModel.normalizedServerURL("ftp://x"))
    }

    private func makeStore() throws -> StorytellerAccountStore {
        let store = StorytellerAccountStore(defaults: UserDefaults(suiteName: "STVM-\(UUID().uuidString)")!,
                                            secrets: StorytellerAPIClientTests.MemorySecrets())
        try store.save(StorytellerAccount(connectionID: "c", serverURL: "http://h", userID: "u", username: "rob",
                                          serverVersion: nil, addedAt: Date(), lastSignedInAt: nil), password: "pw", token: "t")
        return store
    }

    private func page(_ titles: [String?], offset: Int) -> Data {
        let books: [[String: Any]] = titles.enumerated().map { index, title in
            if let title {
                return ["uuid": "b\(offset + index)", "title": title,
                        "audiobook": ["uuid": "a", "fingerprint": "d:1:1:1", "duration": 60.0],
                        "authors": [["name": "Author \(index)", "uuid": "x", "role": NSNull()]]]
            }
            return ["uuid": "e\(offset + index)", "title": "Ebook \(index)", "ebook": ["uuid": "e"]]
        }
        return try! JSONSerialization.data(withJSONObject: books)
    }

    func testPickerFindsReadingBooksAcrossEntireCatalog() async throws {
        let store = try makeStore()
        let transport = Stub()
        var catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: page(Array(repeating: nil, count: 50), offset: 0)) as? [[String: Any]])
        catalog += try XCTUnwrap(JSONSerialization.jsonObject(with: page(["Zebra", "Alpha", "Finished", "Untouched"], offset: 50)) as? [[String: Any]])
        catalog[50]["status"] = ["uuid": "s", "name": "Reading"]
        catalog[50]["position"] = ["timestamp": 2000, "locator": ["href": "a.mp3", "type": "audio/mpeg", "locations": ["totalProgression": 0.6]]]
        catalog[51]["status"] = ["uuid": "s", "name": "Downloads"]
        catalog[51]["position"] = ["timestamp": 3000, "locator": ["href": "a.mp3", "type": "audio/mpeg", "locations": ["totalProgression": 0.2]]]
        catalog[52]["status"] = ["uuid": "s", "name": "Read"]
        transport.on(path: "/api/v2/books", body: try JSONSerialization.data(withJSONObject: catalog))
        let persistence = PersistenceController(inMemory: true)
        let connection = StorytellerConnectionService(store: store, transport: transport)
        let coordinator = StorytellerImportCoordinator(context: persistence.viewContext, accounts: store, connection: connection)
        let viewModel = StorytellerImportViewModel(coordinator: coordinator, store: store, connection: connection)

        await viewModel.reload()

        XCTAssertEqual(viewModel.books.count, 4)
        XCTAssertEqual(viewModel.sections.reading.map(\.title), ["Alpha", "Zebra"])
        XCTAssertEqual(viewModel.sections.available.map(\.title), ["Untouched"])
        XCTAssertEqual(viewModel.sections.finished.map(\.title), ["Finished"])
        let imported = Audiobook(context: persistence.viewContext)
        imported.id = UUID(); imported.title = "Zebra"; imported.dateAdded = Date()
        imported.fileURL = URL(fileURLWithPath: "/tmp/zebra.mp3")
        try ExternalLinkRepository(context: persistence.viewContext).findOrCreateLink(
            for: .init(provider: .storyteller, connectionID: "c", remoteAccountID: "u", remoteBookID: "b50"),
            audiobook: imported)
        XCTAssertEqual(viewModel.sections.inAudara.map(\.title), ["Zebra"])
        XCTAssertEqual(viewModel.sections.reading.map(\.title), ["Alpha"])
        viewModel.searchText = "Zebra"
        XCTAssertEqual(viewModel.sections.inAudara.map(\.title), ["Zebra"])
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertNil(transport.requests.first?.url?.query)
    }

    func testPickerShowsSignInMessageWhenNotConnected() async throws {
        let store = StorytellerAccountStore(defaults: UserDefaults(suiteName: "STVM-\(UUID().uuidString)")!,
                                            secrets: StorytellerAPIClientTests.MemorySecrets())
        let persistence = PersistenceController(inMemory: true)
        let connection = StorytellerConnectionService(store: store, transport: Stub())
        let coordinator = StorytellerImportCoordinator(context: persistence.viewContext, accounts: store, connection: connection)
        let viewModel = StorytellerImportViewModel(coordinator: coordinator, store: store, connection: connection)

        XCTAssertFalse(viewModel.isConnected)
        await viewModel.reload()
        XCTAssertEqual(viewModel.errorMessage, "Connect to Storyteller in Settings first.")
    }

    func testSignOutDiscardsQueuedWorkButKeepsBooks() throws {
        let store = try makeStore()
        store.bumpGeneration()
        let persistence = PersistenceController(inMemory: true)
        let context = persistence.viewContext
        let book = Audiobook(context: context)
        book.id = UUID(); book.title = "T"; book.dateAdded = Date(); book.fileURL = URL(fileURLWithPath: "/tmp/x.mp3")
        let repository = ExternalLinkRepository(context: context)
        try repository.findOrCreateLink(for: .init(provider: .storyteller, connectionID: "c", remoteAccountID: "u", remoteBookID: "b"), audiobook: book)
        try repository.enqueue(.init(channel: .status, intent: .reading, occurredAt: Date()), for: book, accountGeneration: store.accountGeneration)
        try context.save()

        let viewModel = StorytellerSettingsViewModel(store: store, connection: StorytellerConnectionService(store: store, transport: Stub()), context: context)
        viewModel.signOut()

        XCTAssertNil(viewModel.account)
        XCTAssertFalse(store.isConnected)
        XCTAssertEqual(try context.count(for: ExternalSyncMutation.fetchRequest()), 0)
        XCTAssertEqual(book.externalLink?.linkState, "inactive")
        XCTAssertFalse(book.isDeleted)
    }
}
