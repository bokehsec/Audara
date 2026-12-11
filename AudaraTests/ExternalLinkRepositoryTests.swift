import XCTest
import CoreData
@testable import Audara

/// ST-01 contract tests for linked-book persistence and the durable sync outbox.
@MainActor
final class ExternalLinkRepositoryTests: XCTestCase {

    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!
    private var repository: ExternalLinkRepository!

    private let identity = ExternalBookIdentity(
        provider: .storyteller,
        connectionID: "conn-1",
        remoteAccountID: "user-a",
        remoteBookID: "56bdd7d2-152f-44d5-b064-11a4e2d02022"
    )

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
        repository = ExternalLinkRepository(context: context)
    }

    override func tearDown() {
        repository = nil
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    private func makeAudiobook(title: String = "Catch-22") -> Audiobook {
        let book = Audiobook(context: context)
        book.id = UUID()
        book.title = title
        book.dateAdded = Date()
        book.fileURL = URL(fileURLWithPath: "/tmp/\(UUID().uuidString).m4b")
        return book
    }

    private func progress(_ seconds: Double, at ms: Int64) -> ExternalSyncMutationDraft {
        ExternalSyncMutationDraft(
            channel: .position, intent: .progress,
            occurredAt: Date(timeIntervalSince1970: Double(ms) / 1000),
            positionSeconds: seconds, durationSeconds: 1000
        )
    }

    // MARK: - Links

    func testOrdinaryBookProducesNoWork() throws {
        let book = makeAudiobook()
        let mutation = try repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1)
        XCTAssertNil(mutation)
        XCTAssertEqual(try repository.deliverableMutations(accountGeneration: 1).count, 0)
    }

    func testFindOrCreateIsIdempotentAndSurvivesSave() throws {
        let book = makeAudiobook()
        let first = try repository.findOrCreateLink(for: identity, audiobook: book)
        let second = try repository.findOrCreateLink(for: identity, audiobook: book)
        XCTAssertEqual(first.objectID, second.objectID)
        try context.save()
        XCTAssertEqual(try repository.link(for: identity)?.audiobook?.id, book.id)
        XCTAssertEqual(book.externalLink?.remoteBookID, identity.remoteBookID)
    }

    func testSameTitleDifferentRemoteIDsStayDistinct() throws {
        let a = makeAudiobook(title: "Hatchet")
        let b = makeAudiobook(title: "Hatchet")
        let other = ExternalBookIdentity(provider: .storyteller, connectionID: "conn-1",
                                         remoteAccountID: "user-a", remoteBookID: "other-book")
        let linkA = try repository.findOrCreateLink(for: identity, audiobook: a)
        let linkB = try repository.findOrCreateLink(for: other, audiobook: b)
        XCTAssertNotEqual(linkA.objectID, linkB.objectID)
    }

    func testLinkCannotMoveToAnotherAudiobook() throws {
        try repository.findOrCreateLink(for: identity, audiobook: makeAudiobook())
        XCTAssertThrowsError(try repository.findOrCreateLink(for: identity, audiobook: makeAudiobook())) {
            XCTAssertEqual($0 as? ExternalLinkRepositoryError, .linkBelongsToAnotherAudiobook)
        }
    }

    func testDeletingAudiobookRemovesLinkAndPendingWork() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        try repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1)
        try context.save()

        context.delete(book)
        try context.save()

        XCTAssertNil(try repository.link(for: identity))
        XCTAssertEqual(try context.count(for: ExternalSyncMutation.fetchRequest()), 0)
    }

    func testUnlinkKeepsAudiobook() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        try repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1)
        try context.save()

        repository.unlink(book)
        try context.save()

        XCTAssertFalse(book.isDeleted)
        XCTAssertNil(book.externalLink)
        XCTAssertEqual(try context.count(for: ExternalSyncMutation.fetchRequest()), 0)
    }

    // MARK: - Outbox

    func testEnqueuePreservesOccurrenceTimeInMilliseconds() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        // A Watch event in whole seconds must keep its original time, not the flush time.
        let watchTime = Date(timeIntervalSince1970: 1_790_264_045)
        let draft = ExternalSyncMutationDraft(channel: .position, intent: .progress,
                                              occurredAt: watchTime, positionSeconds: 42)
        let mutation = try XCTUnwrap(repository.enqueue(draft, for: book, accountGeneration: 1,
                                                        now: Date(timeIntervalSince1970: 1_800_000_000)))
        XCTAssertEqual(mutation.occurredAtMs, 1_790_264_045_000)
    }

    func testNewerProgressCoalescesOlderPendingProgress() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        try repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1)
        try repository.enqueue(progress(20, at: 2_000), for: book, accountGeneration: 1)
        let pending = try repository.deliverableMutations(accountGeneration: 1)
        XCTAssertEqual(pending.map(\.positionSeconds), [20])
    }

    func testRewindWithLaterEventTimeIsKept() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        try repository.enqueue(progress(500, at: 1_000), for: book, accountGeneration: 1)
        try repository.enqueue(progress(30, at: 2_000), for: book, accountGeneration: 1)
        // Event order wins, not "furthest position".
        XCTAssertEqual(try repository.deliverableMutations(accountGeneration: 1).map(\.positionSeconds), [30])
    }

    func testCompletionIsNotCoalescedAndCancelsStaleReading() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        try repository.enqueue(.init(channel: .status, intent: .reading, occurredAt: Date(timeIntervalSince1970: 1)),
                               for: book, accountGeneration: 1)
        try repository.enqueue(progress(900, at: 2_000), for: book, accountGeneration: 1)
        try repository.enqueue(.init(channel: .position, intent: .completion,
                                     occurredAt: Date(timeIntervalSince1970: 3), positionSeconds: 1000),
                               for: book, accountGeneration: 1)
        try repository.enqueue(progress(0, at: 4_000), for: book, accountGeneration: 1)

        let intents = try repository.deliverableMutations(accountGeneration: 1).map(\.intent)
        XCTAssertEqual(intents, ["completion", "progress"])
    }

    func testOldAcknowledgementDoesNotRemoveNewerMutation() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        let old = try XCTUnwrap(repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1))
        repository.markInFlight(old)
        let oldID = try XCTUnwrap(old.id)
        // In-flight work is not coalesced away; a newer change queues behind it.
        let newer = try XCTUnwrap(repository.enqueue(progress(20, at: 2_000), for: book, accountGeneration: 1))

        try repository.acknowledge(mutationID: oldID, remoteTimestampMs: 1_000)

        XCTAssertTrue(old.isDeleted)
        XCTAssertFalse(newer.isDeleted)
        XCTAssertEqual(try repository.deliverableMutations(accountGeneration: 1).map(\.positionSeconds), [20])
        XCTAssertEqual(book.externalLink?.lastAcknowledgedRemoteTimestampMs, 1_000)
    }

    func testSupersededWriteIsDroppedAndLaterWorkStillDelivers() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        let stale = try XCTUnwrap(repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1))
        repository.markInFlight(stale)
        try repository.enqueue(progress(20, at: 5_000), for: book, accountGeneration: 1)

        try repository.supersede(mutationID: try XCTUnwrap(stale.id))

        XCTAssertEqual(try repository.deliverableMutations(accountGeneration: 1).map(\.positionSeconds), [20])
    }

    func testRetryKeepsWorkWithoutAttemptLimit() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        let mutation = try XCTUnwrap(repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1))
        let id = try XCTUnwrap(mutation.id)
        let now = Date(timeIntervalSince1970: 10_000)
        for _ in 0..<20 {
            repository.markInFlight(mutation)
            try repository.scheduleRetry(mutationID: id, at: now.addingTimeInterval(60))
        }
        XCTAssertEqual(mutation.attempts, 20)
        XCTAssertTrue(try repository.deliverableMutations(accountGeneration: 1, now: now).isEmpty)
        XCTAssertEqual(try repository.deliverableMutations(accountGeneration: 1, now: now.addingTimeInterval(61)).count, 1)
    }

    func testWrongGenerationWorkNeverDelivers() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        try repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1)
        XCTAssertTrue(try repository.deliverableMutations(accountGeneration: 2).isEmpty)

        try repository.discardMutations(notMatchingGeneration: 2, connectionID: "conn-1")
        XCTAssertEqual(try context.count(for: ExternalSyncMutation.fetchRequest()), 0)
    }

    func testDifferentUserDeactivatesLinksAndProducesNoWork() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        try repository.deactivateLinks(connectionID: "conn-1", exceptAccount: "user-b")

        XCTAssertNil(try repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 3))

        try repository.reactivateLinks(connectionID: "conn-1", remoteAccountID: "user-a")
        XCTAssertNotNil(try repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 3))
    }

    func testDownloadOnlyLinkSendsStatusButNotPositions() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book, syncMode: .downloadOnly)
        XCTAssertNil(try repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1))
        XCTAssertNotNil(try repository.enqueue(.init(channel: .status, intent: .reading, occurredAt: Date()),
                                               for: book, accountGeneration: 1))
    }

    func testBlockedWorkWaitsUntilUnblocked() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        let mutation = try XCTUnwrap(repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1))
        try repository.block(mutationID: try XCTUnwrap(mutation.id), reason: "authenticationRequired")
        XCTAssertTrue(try repository.deliverableMutations(accountGeneration: 1).isEmpty)

        try repository.unblockAll(accountGeneration: 1)
        XCTAssertEqual(try repository.deliverableMutations(accountGeneration: 1).count, 1)
    }

    func testInFlightWorkIsRequeuedAfterRelaunch() throws {
        let book = makeAudiobook()
        try repository.findOrCreateLink(for: identity, audiobook: book)
        let mutation = try XCTUnwrap(repository.enqueue(progress(10, at: 1_000), for: book, accountGeneration: 1))
        repository.markInFlight(mutation)
        try context.save()

        let relaunched = ExternalLinkRepository(context: context)
        try relaunched.requeueInFlight()
        XCTAssertEqual(try relaunched.deliverableMutations(accountGeneration: 1).count, 1)
    }

    // MARK: - Import jobs

    func testImportJobIsReusedUntilTerminal() throws {
        XCTAssertNil(try repository.activeImportJob(for: identity))
        let job = repository.createImportJob(for: identity, accountGeneration: 1, representation: "audiobook")
        XCTAssertEqual(try repository.activeImportJob(for: identity)?.objectID, job.objectID)

        repository.update(job, state: .committed)
        XCTAssertNil(try repository.activeImportJob(for: identity))
        XCTAssertTrue(try repository.unfinishedImportJobs().isEmpty)
    }
}
