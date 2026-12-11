//
//  ExternalLinkRepository.swift
//  Audara
//
//  Persistence for books imported from a remote source (Storyteller first):
//  the link between a local audiobook and its remote book, the durable outbox
//  of progress/status changes to send back, and the import job journal.
//
//  Plan: docs/planning/2026-09-24-storyteller-selective-import-implementation-plan.md (ST-01)
//

import CoreData
import Foundation

/// A remote content provider. Local books have no provider and never produce network work.
enum ExternalProvider: String, CaseIterable {
    case storyteller
}

/// Stable identity of a remote book for one verified account on one connection.
/// Titles, filenames and server URLs are deliberately not part of identity.
struct ExternalBookIdentity: Hashable {
    let provider: ExternalProvider
    let connectionID: String
    let remoteAccountID: String
    let remoteBookID: String
}

enum ExternalSyncMode: String {
    /// Positions and statuses are sent back.
    case full
    /// Imported audio only; only the Reading status is sent (e.g. unmappable readaloud).
    case downloadOnly
}

enum ExternalLinkState: String {
    case active
    /// Account signed out or a different user signed in; retained for provenance, sends nothing.
    case inactive
    /// Server assets changed so positions can no longer be mapped safely.
    case mappingInvalid
}

enum ExternalSyncChannel: String {
    case position
    case status
}

enum ExternalSyncIntent: String {
    /// Ordinary listening progress; later progress supersedes earlier pending progress.
    case progress
    /// The listener finished the book. Sent as an end-of-book position, then Read if needed.
    case completion
    /// "Start again" on a finished book: Reading status plus a zero position.
    case restart
    /// Reading status after import.
    case reading
    /// Explicit Read status (completion fallback when the server did not promote the book).
    case read

    var isCoalescable: Bool { self == .progress }
}

enum ExternalSyncMutationState: String {
    case pending
    case inFlight
    /// Needs user or account action (e.g. sign-in); retained until resolved or discarded.
    case blocked
}

enum ExternalImportJobState: String {
    case selected
    case downloading
    case verifying
    case importing
    case committed
    case failed
    case cancelled

    var isTerminal: Bool { self == .committed || self == .failed || self == .cancelled }
}

/// A change to queue for delivery. `occurredAt` is when the listening actually happened
/// (e.g. the Watch's timestamp), never the time the change is flushed.
struct ExternalSyncMutationDraft {
    let channel: ExternalSyncChannel
    let intent: ExternalSyncIntent
    let occurredAt: Date
    var positionSeconds: Double = 0
    var durationSeconds: Double = 0
}

enum ExternalLinkRepositoryError: Error, Equatable {
    case linkBelongsToAnotherAudiobook
    case linkNotActive
    case noLink
}

@MainActor
final class ExternalLinkRepository {
    private let context: NSManagedObjectContext

    init(context: NSManagedObjectContext) {
        self.context = context
    }

    // MARK: - Links

    func link(for identity: ExternalBookIdentity) throws -> ExternalBookLink? {
        let request = ExternalBookLink.fetchRequest()
        request.predicate = Self.identityPredicate(identity)
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    func link(for audiobook: Audiobook) -> ExternalBookLink? {
        audiobook.externalLink
    }

    /// Returns the link for `identity`, creating it on `audiobook` if absent.
    /// Idempotent for retries; refuses to move an existing link to a different book.
    @discardableResult
    func findOrCreateLink(
        for identity: ExternalBookIdentity,
        audiobook: Audiobook,
        remoteTitle: String? = nil,
        syncMode: ExternalSyncMode = .full,
        now: Date = Date()
    ) throws -> ExternalBookLink {
        if let existing = try link(for: identity) {
            if let owner = existing.audiobook, owner.objectID != audiobook.objectID {
                throw ExternalLinkRepositoryError.linkBelongsToAnotherAudiobook
            }
            existing.audiobook = audiobook
            return existing
        }
        let link = ExternalBookLink(context: context)
        link.id = UUID()
        link.provider = identity.provider.rawValue
        link.connectionID = identity.connectionID
        link.remoteAccountID = identity.remoteAccountID
        link.remoteBookID = identity.remoteBookID
        link.remoteTitle = remoteTitle
        link.syncMode = syncMode.rawValue
        link.linkState = ExternalLinkState.active.rawValue
        link.createdAt = now
        link.audiobook = audiobook
        return link
    }

    /// Removes the link and its pending work. The local audiobook and its audio are untouched.
    func unlink(_ audiobook: Audiobook) {
        guard let link = audiobook.externalLink else { return }
        context.delete(link)
    }

    // MARK: - Outbox

    /// Queues a change for a linked book in the caller's context without saving, so the
    /// caller can commit it in the same save as the local playback state.
    /// Ordinary books (no link) and inactive links produce no work.
    @discardableResult
    func enqueue(
        _ draft: ExternalSyncMutationDraft,
        for audiobook: Audiobook,
        accountGeneration: Int64,
        now: Date = Date()
    ) throws -> ExternalSyncMutation? {
        guard let link = audiobook.externalLink else { return nil }
        guard link.linkState == ExternalLinkState.active.rawValue else { return nil }
        if link.syncMode == ExternalSyncMode.downloadOnly.rawValue, draft.channel == .position {
            return nil
        }

        let occurredAtMs = Self.milliseconds(draft.occurredAt)
        if draft.intent.isCoalescable {
            try deletePendingProgress(for: link, notNewerThan: occurredAtMs)
        }
        if draft.intent == .completion {
            // A finished book must never be reopened by an older Reading write.
            try deletePending(for: link, intents: [.reading, .progress])
        }

        let mutation = ExternalSyncMutation(context: context)
        mutation.id = UUID()
        mutation.sequence = try nextSequence()
        mutation.channel = draft.channel.rawValue
        mutation.intent = draft.intent.rawValue
        mutation.occurredAtMs = occurredAtMs
        mutation.positionSeconds = draft.positionSeconds.isFinite ? max(0, draft.positionSeconds) : 0
        mutation.durationSeconds = draft.durationSeconds.isFinite ? max(0, draft.durationSeconds) : 0
        mutation.accountGeneration = accountGeneration
        mutation.state = ExternalSyncMutationState.pending.rawValue
        mutation.attempts = 0
        mutation.createdAt = now
        mutation.link = link
        return mutation
    }

    /// Deliverable work for the current account generation, oldest first.
    /// Excludes blocked work, work scheduled for later, and work on non-active links.
    func deliverableMutations(accountGeneration: Int64, now: Date = Date(), limit: Int = 50) throws -> [ExternalSyncMutation] {
        let request = ExternalSyncMutation.fetchRequest()
        request.predicate = NSPredicate(
            format: "state == %@ AND accountGeneration == %lld AND link.linkState == %@ AND (nextAttemptAt == nil OR nextAttemptAt <= %@)",
            ExternalSyncMutationState.pending.rawValue,
            accountGeneration,
            ExternalLinkState.active.rawValue,
            now as NSDate
        )
        request.sortDescriptors = [NSSortDescriptor(key: "sequence", ascending: true)]
        request.fetchLimit = limit
        return try context.fetch(request)
    }

    func markInFlight(_ mutation: ExternalSyncMutation) {
        mutation.state = ExternalSyncMutationState.inFlight.rawValue
        mutation.attempts += 1
    }

    /// Removes exactly the acknowledged mutation. Newer queued work for the same book is kept.
    func acknowledge(mutationID: UUID, remoteTimestampMs: Int64? = nil) throws {
        guard let mutation = try mutation(id: mutationID) else { return }
        if let remoteTimestampMs, let link = mutation.link,
           remoteTimestampMs > link.lastAcknowledgedRemoteTimestampMs {
            link.lastAcknowledgedRemoteTimestampMs = remoteTimestampMs
        }
        context.delete(mutation)
    }

    /// The server already holds a newer event (409): drop this write without retrying it.
    func supersede(mutationID: UUID) throws {
        guard let mutation = try mutation(id: mutationID) else { return }
        context.delete(mutation)
    }

    /// Transient failure: keep the work and retry later. Never discarded after N attempts.
    func scheduleRetry(mutationID: UUID, at date: Date) throws {
        guard let mutation = try mutation(id: mutationID) else { return }
        mutation.state = ExternalSyncMutationState.pending.rawValue
        mutation.nextAttemptAt = date
    }

    func block(mutationID: UUID, reason: String) throws {
        guard let mutation = try mutation(id: mutationID) else { return }
        mutation.state = ExternalSyncMutationState.blocked.rawValue
        mutation.blockedReason = reason
    }

    /// Returns blocked work for the current generation to the queue (e.g. after re-sign-in).
    func unblockAll(accountGeneration: Int64) throws {
        let request = ExternalSyncMutation.fetchRequest()
        request.predicate = NSPredicate(
            format: "state == %@ AND accountGeneration == %lld",
            ExternalSyncMutationState.blocked.rawValue, accountGeneration
        )
        for mutation in try context.fetch(request) {
            mutation.state = ExternalSyncMutationState.pending.rawValue
            mutation.blockedReason = nil
            mutation.nextAttemptAt = nil
        }
    }

    /// After a crash or relaunch, in-flight work was never acknowledged; make it deliverable again.
    func requeueInFlight() throws {
        let request = ExternalSyncMutation.fetchRequest()
        request.predicate = NSPredicate(format: "state == %@", ExternalSyncMutationState.inFlight.rawValue)
        for mutation in try context.fetch(request) {
            mutation.state = ExternalSyncMutationState.pending.rawValue
        }
    }

    /// Sign-out or account change: work created under any other generation can never be sent.
    func discardMutations(notMatchingGeneration generation: Int64, connectionID: String) throws {
        let request = ExternalSyncMutation.fetchRequest()
        request.predicate = NSPredicate(
            format: "accountGeneration != %lld AND link.connectionID == %@", generation, connectionID
        )
        for mutation in try context.fetch(request) {
            context.delete(mutation)
        }
    }

    /// Marks every link on a connection whose account is not `remoteAccountID` inactive,
    /// so a different user never inherits another user's links.
    func deactivateLinks(connectionID: String, exceptAccount remoteAccountID: String?) throws {
        let request = ExternalBookLink.fetchRequest()
        if let remoteAccountID {
            request.predicate = NSPredicate(
                format: "connectionID == %@ AND remoteAccountID != %@", connectionID, remoteAccountID
            )
        } else {
            request.predicate = NSPredicate(format: "connectionID == %@", connectionID)
        }
        for link in try context.fetch(request) {
            link.linkState = ExternalLinkState.inactive.rawValue
        }
    }

    /// Re-activates links for the verified account after it signs in again.
    func reactivateLinks(connectionID: String, remoteAccountID: String) throws {
        let request = ExternalBookLink.fetchRequest()
        request.predicate = NSPredicate(
            format: "connectionID == %@ AND remoteAccountID == %@ AND linkState == %@",
            connectionID, remoteAccountID, ExternalLinkState.inactive.rawValue
        )
        for link in try context.fetch(request) {
            link.linkState = ExternalLinkState.active.rawValue
        }
    }

    // MARK: - Import jobs

    /// The unfinished job for `identity`, if any — retries and duplicate taps reuse it.
    func activeImportJob(for identity: ExternalBookIdentity) throws -> ExternalImportJob? {
        let request = ExternalImportJob.fetchRequest()
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            Self.identityPredicate(identity),
            NSPredicate(format: "NOT (state IN %@)", [
                ExternalImportJobState.committed.rawValue,
                ExternalImportJobState.failed.rawValue,
                ExternalImportJobState.cancelled.rawValue
            ])
        ])
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: false)]
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    func createImportJob(
        for identity: ExternalBookIdentity,
        accountGeneration: Int64,
        representation: String,
        now: Date = Date()
    ) -> ExternalImportJob {
        let job = ExternalImportJob(context: context)
        job.id = UUID()
        job.provider = identity.provider.rawValue
        job.connectionID = identity.connectionID
        job.remoteAccountID = identity.remoteAccountID
        job.remoteBookID = identity.remoteBookID
        job.accountGeneration = accountGeneration
        job.representation = representation
        job.state = ExternalImportJobState.selected.rawValue
        job.createdAt = now
        job.updatedAt = now
        return job
    }

    func update(_ job: ExternalImportJob, state: ExternalImportJobState, error: String? = nil, now: Date = Date()) {
        job.state = state.rawValue
        job.errorSummary = error
        job.updatedAt = now
    }

    func unfinishedImportJobs() throws -> [ExternalImportJob] {
        let request = ExternalImportJob.fetchRequest()
        request.predicate = NSPredicate(format: "NOT (state IN %@)", [
            ExternalImportJobState.committed.rawValue,
            ExternalImportJobState.failed.rawValue,
            ExternalImportJobState.cancelled.rawValue
        ])
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: true)]
        return try context.fetch(request)
    }

    // MARK: - Helpers

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func identityPredicate(_ identity: ExternalBookIdentity) -> NSPredicate {
        NSPredicate(
            format: "provider == %@ AND connectionID == %@ AND remoteAccountID == %@ AND remoteBookID == %@",
            identity.provider.rawValue, identity.connectionID, identity.remoteAccountID, identity.remoteBookID
        )
    }

    private func mutation(id: UUID) throws -> ExternalSyncMutation? {
        let request = ExternalSyncMutation.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    private func nextSequence() throws -> Int64 {
        let request = ExternalSyncMutation.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "sequence", ascending: false)]
        request.fetchLimit = 1
        let highest = try context.fetch(request).first?.sequence ?? 0
        return highest + 1
    }

    private func deletePendingProgress(for link: ExternalBookLink, notNewerThan occurredAtMs: Int64) throws {
        let request = ExternalSyncMutation.fetchRequest()
        request.predicate = NSPredicate(
            format: "link == %@ AND intent == %@ AND state == %@ AND occurredAtMs <= %lld",
            link, ExternalSyncIntent.progress.rawValue, ExternalSyncMutationState.pending.rawValue, occurredAtMs
        )
        for mutation in try context.fetch(request) {
            context.delete(mutation)
        }
    }

    private func deletePending(for link: ExternalBookLink, intents: [ExternalSyncIntent]) throws {
        let request = ExternalSyncMutation.fetchRequest()
        request.predicate = NSPredicate(
            format: "link == %@ AND state == %@ AND intent IN %@",
            link, ExternalSyncMutationState.pending.rawValue, intents.map(\.rawValue)
        )
        for mutation in try context.fetch(request) {
            context.delete(mutation)
        }
    }
}
