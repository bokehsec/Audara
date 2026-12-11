import XCTest
import CoreData
import Combine
@testable import Audara

/// Covers the audiobook library's listening-state filter: the predicates behind
/// each segment, the counts that badge the chips, and the rule that hides the
/// control until the library actually spans more than one state.
@MainActor
final class LibraryFilterTests: XCTestCase {

    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
        // `LibraryViewModel` restores the last-used filter from UserDefaults,
        // which is shared across the whole test run (and with any prior app
        // launch on this simulator). Clear it so each case starts on `.all`.
        UserDefaults.standard.removeObject(forKey: "LibraryFilterOption")
        UserDefaults.standard.removeObject(forKey: "LibrarySortOption")
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "LibraryFilterOption")
        UserDefaults.standard.removeObject(forKey: "LibrarySortOption")
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    // MARK: - Helpers

    @discardableResult
    private func makeAudiobook(
        title: String,
        currentTime: TimeInterval = 0,
        isCompleted: Bool = false
    ) -> Audiobook {
        let book = Audiobook(context: context)
        book.id = UUID()
        book.title = title
        book.dateAdded = Date()
        book.fileURL = URL(fileURLWithPath: "/tmp/\(UUID().uuidString).m4b")
        book.duration = 3600
        book.currentTime = currentTime
        book.isCompleted = isCompleted
        book.metadataLookupAttempted = true
        return book
    }

    private func fetch(_ filter: LibraryFilter) throws -> [Audiobook] {
        let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        request.predicate = filter.predicate
        return try context.fetch(request)
    }

    func testCatalogPlayRestartsOnlyCompletedEndPositions() {
        let book = makeAudiobook(title: "Finished", currentTime: 3600, isCompleted: true)
        XCTAssertTrue(book.shouldRestartCompletedPlayback)
        XCTAssertFalse(book.hasCatalogResumePosition)

        book.currentTime = 7200
        XCTAssertTrue(book.shouldRestartCompletedPlayback, "Older out-of-range end positions also restart")
        book.currentTime = 120
        XCTAssertFalse(book.shouldRestartCompletedPlayback)
        XCTAssertTrue(book.hasCatalogResumePosition, "A mid-book position remains resumable")

        book.currentTime = 3600
        book.isCompleted = false
        XCTAssertFalse(book.shouldRestartCompletedPlayback, "Completion classification is required")
        book.duration = 0
        XCTAssertFalse(book.shouldRestartCompletedPlayback)
        book.duration = .infinity
        XCTAssertFalse(book.shouldRestartCompletedPlayback)
    }

    // MARK: - Predicates

    func testAllFilterHasNoPredicate() {
        XCTAssertNil(LibraryFilter.all.predicate)
    }

    func testInProgressMatchesOnlyStartedUnfinishedBooks() throws {
        makeAudiobook(title: "Started", currentTime: 120)
        makeAudiobook(title: "Untouched", currentTime: 0)
        makeAudiobook(title: "Done", currentTime: 3600, isCompleted: true)
        try context.save()

        let titles = try fetch(.inProgress).compactMap(\.title)
        XCTAssertEqual(titles, ["Started"])
    }

    func testNotStartedMatchesOnlyUnplayedBooks() throws {
        makeAudiobook(title: "Started", currentTime: 120)
        makeAudiobook(title: "Untouched", currentTime: 0)
        try context.save()

        let titles = try fetch(.notStarted).compactMap(\.title)
        XCTAssertEqual(titles, ["Untouched"])
    }

    func testFinishedMatchesOnlyCompletedBooks() throws {
        makeAudiobook(title: "Started", currentTime: 120)
        makeAudiobook(title: "Done", currentTime: 3600, isCompleted: true)
        try context.save()

        let titles = try fetch(.finished).compactMap(\.title)
        XCTAssertEqual(titles, ["Done"])
    }

    /// A finished book must land in exactly one segment. `isCompleted` wins over
    /// whatever `currentTime` happens to hold — a book marked finished early
    /// still has `currentTime > 0` and must not also count as in-progress.
    func testCompletedBookAppearsOnlyInFinished() throws {
        makeAudiobook(title: "Marked Done Early", currentTime: 60, isCompleted: true)
        try context.save()

        XCTAssertEqual(try fetch(.finished).count, 1)
        XCTAssertEqual(try fetch(.inProgress).count, 0)
        XCTAssertEqual(try fetch(.notStarted).count, 0)
    }

    /// Every book must fall into exactly one of the three narrowing segments, so
    /// they sum to the unfiltered total with no double-counting or gaps.
    func testSegmentsPartitionTheLibrary() throws {
        makeAudiobook(title: "A", currentTime: 0)
        makeAudiobook(title: "B", currentTime: 500)
        makeAudiobook(title: "C", currentTime: 3600, isCompleted: true)
        makeAudiobook(title: "D", currentTime: 0, isCompleted: true)
        try context.save()

        let partitioned = try fetch(.inProgress).count
            + fetch(.notStarted).count
            + fetch(.finished).count
        XCTAssertEqual(partitioned, try fetch(.all).count)
        XCTAssertEqual(partitioned, 4)
    }

    // MARK: - Counts & control visibility

    func testFilterCountsReflectLibraryComposition() async throws {
        makeAudiobook(title: "A", currentTime: 0)
        makeAudiobook(title: "B", currentTime: 500)
        makeAudiobook(title: "C", currentTime: 3600, isCompleted: true)
        try context.save()

        let viewModel = LibraryViewModel(viewContext: context)
        // Counts are refreshed off the synchronous init path.
        await Task.yield()

        XCTAssertEqual(viewModel.filterCounts[.all], 3)
        XCTAssertEqual(viewModel.filterCounts[.inProgress], 1)
        XCTAssertEqual(viewModel.filterCounts[.notStarted], 1)
        XCTAssertEqual(viewModel.filterCounts[.finished], 1)
    }

    /// The small-library case from the brief: a handful of books all in one
    /// state gains nothing from chips, so the control stays hidden.
    func testFilterControlHiddenWhenLibrarySpansOneState() async throws {
        makeAudiobook(title: "A", currentTime: 0)
        makeAudiobook(title: "B", currentTime: 0)
        makeAudiobook(title: "C", currentTime: 0)
        try context.save()

        let viewModel = LibraryViewModel(viewContext: context)
        await Task.yield()

        XCTAssertFalse(viewModel.shouldShowFilterControl)
    }

    func testFilterControlShownWhenLibrarySpansTwoStates() async throws {
        makeAudiobook(title: "A", currentTime: 0)
        makeAudiobook(title: "B", currentTime: 500)
        try context.save()

        let viewModel = LibraryViewModel(viewContext: context)
        await Task.yield()

        XCTAssertTrue(viewModel.shouldShowFilterControl)
    }

    /// A persisted filter can outlive the books that populated it — finish a
    /// book, delete it, relaunch. The chips must stay visible in that state or
    /// the user is stranded on an empty segment with no way back to "All".
    func testFilterControlStaysVisibleOnNarrowedEmptySegment() async throws {
        makeAudiobook(title: "A", currentTime: 0)
        makeAudiobook(title: "B", currentTime: 0)
        makeAudiobook(title: "C", currentTime: 0)
        try context.save()

        let viewModel = LibraryViewModel(viewContext: context)
        viewModel.filterOption = .finished
        await Task.yield()

        XCTAssertEqual(viewModel.filterCounts[.finished], 0)
        XCTAssertTrue(viewModel.shouldShowFilterControl)
    }

    func testFilterControlHiddenForEmptyLibrary() async throws {
        let viewModel = LibraryViewModel(viewContext: context)
        await Task.yield()

        XCTAssertFalse(viewModel.shouldShowFilterControl)
    }

    // MARK: - Fetch integration

    func testLoadAudiobooksAppliesActiveFilter() async throws {
        makeAudiobook(title: "Started", currentTime: 120)
        makeAudiobook(title: "Untouched", currentTime: 0)
        try context.save()

        let viewModel = LibraryViewModel(viewContext: context)
        viewModel.filterOption = .inProgress
        viewModel.loadAudiobooks()

        XCTAssertEqual(viewModel.audiobooks.compactMap(\.title), ["Started"])
    }

    // MARK: - In Progress carousel

    func testCarouselUsesRecencyIndependentlyOfLibraryFilterAndSort() throws {
        let earlier = makeAudiobook(title: "A", currentTime: 120)
        earlier.lastPlayedDate = Date(timeIntervalSince1970: 100)
        let later = makeAudiobook(title: "Z", currentTime: 300)
        later.lastPlayedDate = Date(timeIntervalSince1970: 200)
        makeAudiobook(title: "Untouched")
        makeAudiobook(title: "Finished", currentTime: 200, isCompleted: true)
        try context.save()

        let viewModel = LibraryViewModel(viewContext: context)
        viewModel.sortOption = .title
        viewModel.loadAudiobooks(refreshMetadata: false)
        XCTAssertEqual(viewModel.inProgressAudiobooks.compactMap(\.title), ["Z", "A"])
        XCTAssertEqual(viewModel.audiobooks.first?.title, "A")

        viewModel.filterOption = .notStarted
        viewModel.loadAudiobooks(refreshMetadata: false)
        XCTAssertEqual(viewModel.audiobooks.compactMap(\.title), ["Untouched"])
        XCTAssertEqual(viewModel.inProgressAudiobooks.compactMap(\.title), ["Z", "A"])
    }

    func testCarouselIncludesStartedBookWithUnknownDuration() throws {
        let book = makeAudiobook(title: "Unknown Duration", currentTime: 20)
        book.duration = 0
        try context.save()
        let viewModel = LibraryViewModel(viewContext: context)
        XCTAssertEqual(viewModel.inProgressAudiobooks.map(\.objectID), [book.objectID])
    }

    func testCarouselRecencyTiesHaveStableIdentityOrder() throws {
        let first = makeAudiobook(title: "First", currentTime: 120)
        first.id = UUID(uuidString: "00000000-0000-0000-0000-000000000002")
        let second = makeAudiobook(title: "Second", currentTime: 120)
        second.id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")
        first.dateAdded = Date(timeIntervalSince1970: 100)
        second.dateAdded = first.dateAdded
        try context.save()
        let viewModel = LibraryViewModel(viewContext: context)
        XCTAssertEqual(viewModel.inProgressAudiobooks.compactMap(\.title), ["Second", "First"])
        viewModel.loadAudiobooks(refreshMetadata: false)
        XCTAssertEqual(viewModel.inProgressAudiobooks.compactMap(\.title), ["Second", "First"])
    }

    func testStartingFinishingAndRestartingRefreshCarouselAndFilterCounts() async throws {
        let book = makeAudiobook(title: "Book")
        try context.save()
        let viewModel = LibraryViewModel(viewContext: context)

        book.currentTime = 120
        try context.save()
        await waitForLibraryUpdate {
            viewModel.inProgressAudiobooks.map(\.objectID) == [book.objectID] &&
                viewModel.filterCounts[.inProgress] == 1
        }

        book.isCompleted = true
        try context.save()
        await waitForLibraryUpdate {
            viewModel.inProgressAudiobooks.isEmpty && viewModel.filterCounts[.finished] == 1
        }

        book.isCompleted = false
        book.currentTime = 0
        try context.save()
        await waitForLibraryUpdate {
            viewModel.inProgressAudiobooks.isEmpty && viewModel.filterCounts[.notStarted] == 1
        }

        book.currentTime = 60
        try context.save()
        await waitForLibraryUpdate {
            viewModel.inProgressAudiobooks.map(\.objectID) == [book.objectID] &&
                viewModel.filterCounts[.inProgress] == 1
        }
        XCTAssertEqual(viewModel.audiobooks.count, 1)
    }

    func testNarrowedListDropsBookWhenItStarts() async throws {
        let book = makeAudiobook(title: "Book")
        try context.save()
        let viewModel = LibraryViewModel(viewContext: context)
        viewModel.filterOption = .notStarted
        viewModel.loadAudiobooks(refreshMetadata: false)

        book.currentTime = 120
        try context.save()
        await waitForLibraryUpdate {
            viewModel.audiobooks.isEmpty && viewModel.inProgressAudiobooks.count == 1
        }
        XCTAssertTrue(viewModel.shouldShowFilterControl)
    }

    func testSameCountReplacementAndRecencyChangeRefreshCarousel() async throws {
        let first = makeAudiobook(title: "First", currentTime: 120)
        first.lastPlayedDate = Date(timeIntervalSince1970: 100)
        let second = makeAudiobook(title: "Second", currentTime: 120)
        second.lastPlayedDate = Date(timeIntervalSince1970: 200)
        try context.save()
        let viewModel = LibraryViewModel(viewContext: context)

        first.lastPlayedDate = Date(timeIntervalSince1970: 300)
        try context.save()
        await waitForLibraryUpdate { viewModel.inProgressAudiobooks.first?.objectID == first.objectID }

        context.delete(first)
        let replacement = makeAudiobook(title: "Replacement", currentTime: 60)
        replacement.lastPlayedDate = Date(timeIntervalSince1970: 400)
        try context.save()
        await waitForLibraryUpdate {
            viewModel.inProgressAudiobooks.map(\.objectID) == [replacement.objectID, second.objectID]
        }
        XCTAssertEqual(viewModel.audiobooks.count, 2)
    }

    func testMergedBackgroundCompletionRefreshesCarousel() async throws {
        let book = makeAudiobook(title: "Book", currentTime: 120)
        try context.save()
        let bookID = book.objectID
        let viewModel = LibraryViewModel(viewContext: context)
        let background = persistenceController.container.newBackgroundContext()

        try await background.perform {
            let backgroundBook = try background.existingObject(with: bookID) as! Audiobook
            backgroundBook.isCompleted = true
            try background.save()
        }
        await waitForLibraryUpdate {
            viewModel.inProgressAudiobooks.isEmpty && viewModel.filterCounts[.finished] == 1
        }
    }

    func testPositionOnlyUpdatesDoNotRefetchCarousel() async throws {
        let book = makeAudiobook(title: "Book", currentTime: 120)
        try context.save()
        let viewModel = LibraryViewModel(viewContext: context)
        var collectionUpdates = 0
        let subscription = viewModel.$inProgressAudiobooks.dropFirst().sink { _ in collectionUpdates += 1 }

        book.currentTime = 240
        try context.save()
        context.processPendingChanges()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(collectionUpdates, 0)
        XCTAssertEqual(viewModel.inProgressAudiobooks.first?.currentTime, 240)
        withExtendedLifetime(subscription) {}
    }

    private func waitForLibraryUpdate(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Library did not reflect the audiobook change")
    }
}
