import XCTest
import CoreData
@testable import Audara

/// Picker clean-up (display title/authors) and the library placeholder lifecycle.
@MainActor
final class StorytellerPickerUXTests: XCTestCase {

    private func book(title: String, authors: [String], uuid: String = "b1") throws -> StorytellerBook {
        let json: [String: Any] = [
            "uuid": uuid, "title": title,
            "audiobook": ["uuid": "a", "fingerprint": "d:1:1:1", "duration": 60.0],
            "authors": authors.map { ["name": $0] }
        ]
        return try JSONDecoder().decode(StorytellerBook.self, from: JSONSerialization.data(withJSONObject: json))
    }

    // MARK: - Display clean-up (cases from the live server, 2026-09-24)

    func testReversedDuplicateAuthorCollapses() throws {
        XCTAssertEqual(try book(title: "Catch-22", authors: ["Heller, Joseph", "Joseph Heller"]).authorLine, "Joseph Heller")
    }

    func testTitleFragmentsFiledAsAuthorsAreDropped() throws {
        let feynman = try book(title: "Surely You're Joking, Mr. Feynman!",
                               authors: ["Feynman, Richard", "SurelyYou'reJoking", "Mr.Feynman!"])
        XCTAssertEqual(feynman.authorLine, "Richard Feynman")
    }

    func testSingleWordAuthorInTitleIsKept() throws {
        XCTAssertEqual(try book(title: "Moby Dick", authors: ["Moby"]).authorLine, "Moby")
    }

    func testMultipleAuthorsTruncate() throws {
        XCTAssertEqual(try book(title: "Hatchet", authors: ["Gary Paulsen", "Peter Coyote"]).authorLine, "Gary Paulsen, Peter Coyote")
        XCTAssertEqual(try book(title: "X", authors: ["A One", "B Two", "C Three"]).authorLine, "A One, B Two et al.")
        XCTAssertNil(try book(title: "X", authors: ["", "  "]).authorLine)
    }

    func testSuffixAfterCommaIsNotReordered() throws {
        XCTAssertEqual(try book(title: "X", authors: ["Martin Luther King, Jr."]).authorLine, "Martin Luther King, Jr.")
    }

    func testDisplayTitleStripsStraySeparators() throws {
        XCTAssertEqual(try book(title: " - 06/16", authors: []).displayTitle, "06/16")
        XCTAssertEqual(try book(title: " - ", authors: []).displayTitle, "Untitled")
        XCTAssertEqual(try book(title: "Catch-22", authors: []).displayTitle, "Catch-22")
    }

    // MARK: - Placeholder lifecycle

    private func makeCoordinator(defaults: UserDefaults) throws -> StorytellerImportCoordinator {
        let store = StorytellerAccountStore(defaults: UserDefaults(suiteName: "STUX-\(UUID().uuidString)")!,
                                            secrets: StorytellerAPIClientTests.MemorySecrets())
        try store.save(StorytellerAccount(connectionID: "c", serverURL: "http://h", userID: "u", username: "rob",
                                          serverVersion: nil, addedAt: Date(), lastSignedInAt: nil), password: "pw", token: "t")
        // No stubbed replies: the book-detail fetch fails, as an unreachable server would.
        let connection = StorytellerConnectionService(store: store, transport: StorytellerAPIClientTests.StubTransport())
        return StorytellerImportCoordinator(context: PersistenceController(inMemory: true).viewContext,
                                            accounts: store, connection: connection, defaults: defaults)
    }

    private func waitUntilSettled(_ coordinator: StorytellerImportCoordinator, _ bookID: String) async {
        for _ in 0..<200 where coordinator.phases[bookID]?.isActive != false {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testFailedImportKeepsPlaceholderUntilDismissed() async throws {
        let defaults = UserDefaults(suiteName: "STUX-\(UUID().uuidString)")!
        let coordinator = try makeCoordinator(defaults: defaults)
        coordinator.startImport(try book(title: "Catch-22", authors: ["Heller, Joseph"]), allowsCellular: false)

        XCTAssertEqual(coordinator.pendingImports.map(\.title), ["Catch-22"])
        XCTAssertEqual(coordinator.pendingImports.first?.author, "Joseph Heller")
        await waitUntilSettled(coordinator, "b1")
        guard case .failed = coordinator.phases["b1"] else { return XCTFail("expected failure, got \(String(describing: coordinator.phases["b1"]))") }
        XCTAssertEqual(coordinator.pendingImports.count, 1)

        coordinator.dismissPendingImport(bookID: "b1")
        XCTAssertTrue(coordinator.pendingImports.isEmpty)
        XCTAssertNil(coordinator.phases["b1"])
        XCTAssertNil(defaults.data(forKey: StorytellerImportCoordinator.pendingImportsKey))
    }

    func testPlaceholderSurvivesRelaunchAsInterrupted() async throws {
        let defaults = UserDefaults(suiteName: "STUX-\(UUID().uuidString)")!
        let first = try makeCoordinator(defaults: defaults)
        first.startImport(try book(title: "Hatchet", authors: ["Gary Paulsen"], uuid: "h1"), allowsCellular: true)
        await waitUntilSettled(first, "h1")

        let relaunched = try makeCoordinator(defaults: defaults)
        XCTAssertEqual(relaunched.pendingImports.map(\.bookID), ["h1"])
        XCTAssertEqual(relaunched.pendingImports.first?.allowsCellular, true)
        guard case .failed = relaunched.phases["h1"] else { return XCTFail("restored placeholder should offer retry") }
    }
}
