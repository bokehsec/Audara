//
//  StorytellerSync.swift
//  Audara
//
//  ST-05: progress, completion and status delivery for Storyteller-linked books.
//
//  Every phone and Watch progress commit already passes through
//  `WatchConnectivityManager.recordAudiobookProgressTimestamp` with the moment the listening
//  happened (the Watch's own time for Watch events). That chokepoint notifies the bridge,
//  which queues a durable change for linked books only. Delivery happens later, off the
//  playback path: the deliverer maps positions to locators and sends them in order.
//
//  Conflict policy (plan §1, decision D2): a 409 means the server holds a newer event, so the
//  write is dropped; the newer server spot is remembered and offered when the book is opened.
//

import Combine
import CoreData
import Foundation
import os
import UIKit

/// A newer position on the server the user may want to jump to.
struct StorytellerRemoteOffer: Equatable, Identifiable {
    let audiobookID: UUID
    let bookTitle: String
    let localSeconds: Double
    let remoteTimestampMs: Int64
    let isApproximate: Bool
    var id: String { "\(audiobookID)-\(remoteTimestampMs)" }
}

@MainActor
final class StorytellerProgressBridge: ObservableObject {
    static let shared = StorytellerProgressBridge()

    @Published private(set) var offer: StorytellerRemoteOffer?

    /// While playing, periodic saves (every 5 s) are queued at most this often per book.
    static let playingEnqueueInterval: TimeInterval = 30
    /// A server position this far from the local one (seconds) is worth offering.
    static let offerThreshold: Double = 15

    private let logger = Logger(subsystem: "com.audara.app", category: "storyteller-progress")
    private let context: NSManagedObjectContext
    private let accounts: StorytellerAccountStore
    private let connection: StorytellerConnectionService
    let deliverer: StorytellerSyncDeliverer
    private var lastEnqueueAt: [UUID: Date] = [:]
    private var deliveryTask: Task<Void, Never>?
    private var deliveryDueAt: Date?
    /// Test hook: whether the given book is playing right now.
    var isPlaying: (UUID) -> Bool = { id in
        AudioManager.shared.isPlaying && AudioManager.shared.currentAudiobook?.id == id
    }
    /// Test hook: the live position for a book loaded in the player.
    var livePosition: (UUID) -> Double? = { id in
        AudioManager.shared.currentAudiobook?.id == id ? AudioManager.shared.currentTime : nil
    }

    init(
        context: NSManagedObjectContext = PersistenceController.shared.viewContext,
        accounts: StorytellerAccountStore = .shared,
        connection: StorytellerConnectionService = StorytellerConnectionService()
    ) {
        self.context = context
        self.accounts = accounts
        self.connection = connection
        self.deliverer = StorytellerSyncDeliverer(context: context, accounts: accounts, connection: connection)
    }

    // MARK: - Event intake

    /// Called from the progress chokepoint on any thread.
    nonisolated static func noteProgressEvent(audiobookID: UUID, at timestamp: TimeInterval) {
        Task { @MainActor in
            StorytellerProgressBridge.shared.handleProgressEvent(audiobookID: audiobookID, at: Date(timeIntervalSince1970: timestamp))
        }
    }

    func handleProgressEvent(audiobookID: UUID, at date: Date) {
        guard let audiobook = fetchAudiobook(audiobookID), let link = audiobook.externalLink,
              link.linkState == ExternalLinkState.active.rawValue else { return }
        let occurredMs = ExternalLinkRepository.milliseconds(date)
        // The import's initial resume carries the server's own timestamp; never echo it.
        guard occurredMs > link.lastAcknowledgedRemoteTimestampMs else { return }

        context.refresh(audiobook, mergeChanges: true)
        let position = livePosition(audiobookID) ?? audiobook.currentTime
        let atEdge = position <= 1 || position >= audiobook.duration - 1
        if audiobook.isCompleted && atEdge {
            recordCompletion(audiobook, at: date)
            return
        }

        let playing = isPlaying(audiobookID)
        if playing, let last = lastEnqueueAt[audiobookID], date.timeIntervalSince(last) < Self.playingEnqueueInterval {
            return
        }
        enqueue(.init(channel: .position, intent: .progress, occurredAt: date,
                      positionSeconds: position, durationSeconds: audiobook.duration), for: audiobook)
        scheduleDelivery(after: playing ? Self.playingEnqueueInterval : 2)
    }

    /// The listener finished the book (natural end, Watch, or "Mark Finished").
    func recordCompletion(_ audiobook: Audiobook, at date: Date = Date()) {
        guard audiobook.externalLink?.linkState == ExternalLinkState.active.rawValue else { return }
        if hasPending(.completion, for: audiobook) { return }
        enqueue(.init(channel: .position, intent: .completion, occurredAt: date,
                      positionSeconds: audiobook.duration, durationSeconds: audiobook.duration), for: audiobook)
        scheduleDelivery(after: 2)
    }

    /// "Mark Unfinished" / start again: Reading, then the current position.
    /// Storyteller never moves a book out of Read on its own.
    func recordRestart(_ audiobook: Audiobook, at date: Date = Date()) {
        guard audiobook.externalLink?.linkState == ExternalLinkState.active.rawValue else { return }
        let position = audiobook.currentTime >= audiobook.duration - 1 ? 0 : audiobook.currentTime
        enqueue(.init(channel: .position, intent: .restart, occurredAt: date,
                      positionSeconds: position, durationSeconds: audiobook.duration), for: audiobook)
        scheduleDelivery(after: 2)
    }

    private func enqueue(_ draft: ExternalSyncMutationDraft, for audiobook: Audiobook) {
        do {
            let repository = ExternalLinkRepository(context: context)
            guard try repository.enqueue(draft, for: audiobook, accountGeneration: accounts.accountGeneration) != nil else { return }
            try context.save()
            if let id = audiobook.id { lastEnqueueAt[id] = draft.occurredAt }
        } catch {
            // Playback continues; the next progress event re-queues the latest position.
            logger.error("Could not queue Storyteller change: \(String(describing: error), privacy: .public)")
            context.rollback()
        }
    }

    private func hasPending(_ intent: ExternalSyncIntent, for audiobook: Audiobook) -> Bool {
        let set = audiobook.externalLink?.mutations as? Set<ExternalSyncMutation> ?? []
        return set.contains { $0.intent == intent.rawValue && $0.state != ExternalSyncMutationState.inFlight.rawValue }
    }

    // MARK: - Delivery scheduling

    /// Coalesces requests: delivery runs at the earliest requested time.
    func scheduleDelivery(after delay: TimeInterval) {
        let due = Date().addingTimeInterval(delay)
        if let current = deliveryDueAt, current <= due, deliveryTask != nil { return }
        deliveryTask?.cancel()
        deliveryDueAt = due
        deliveryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            guard !Task.isCancelled, let self else { return }
            self.deliveryTask = nil
            self.deliveryDueAt = nil
            await self.deliverNow()
        }
    }

    /// Leaving the foreground: ask iOS for a little time to send queued changes now.
    func deliverWithBackgroundTime() {
        var taskID = UIBackgroundTaskIdentifier.invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "StorytellerSync") {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
        Task {
            await deliverNow()
            if taskID != .invalid { UIApplication.shared.endBackgroundTask(taskID) }
        }
    }

    func deliverNow() async {
        guard accounts.isConnected else { return }
        await deliverer.deliverPending()
        if let next = deliverer.nextRetryAt {
            scheduleDelivery(after: max(5, next.timeIntervalSinceNow))
        }
    }

    // MARK: - Cover repair

    /// Books imported before server covers were fetched got generated placeholder art.
    /// Replaces it with the Storyteller cover; books with real art are left alone.
    func repairPlaceholderCovers() async {
        guard accounts.isConnected, let client = try? connection.makeClient() else { return }
        let request = Audiobook.fetchRequest()
        request.predicate = NSPredicate(format: "externalLink.provider == %@ AND externalLink.remoteBookID != nil",
                                        ExternalProvider.storyteller.rawValue)
        guard let books = try? context.fetch(request) else { return }
        var repaired = 0
        for book in books {
            guard book.artwork.map({ PlaceholderArtworkGenerator.isPlaceholder($0, title: book.title, author: book.author) }) ?? true,
                  let bookID = book.externalLink?.remoteBookID else { continue }
            do {
                guard let cover = StorytellerImportCoordinator.libraryArtwork(
                    from: try await client.cover(bookID: bookID, size: nil)) else { continue }
                book.artwork = cover
                repaired += 1
            } catch {
                logger.debug("Cover repair skipped for \(bookID, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        guard repaired > 0 else { return }
        do {
            try context.save()
            // The cache is keyed by object ID, so it would keep serving the placeholder.
            ArtworkCache.shared.reset()
            logger.info("Replaced placeholder art with Storyteller covers for \(repaired) book(s)")
        } catch {
            context.rollback()
        }
    }

    // MARK: - Check on open (decision D2)

    /// When a linked book is opened, offer a newer Storyteller position without seeking.
    func checkRemotePosition(for audiobook: Audiobook) async {
        guard accounts.isConnected, let id = audiobook.id, let link = audiobook.externalLink,
              link.linkState == ExternalLinkState.active.rawValue,
              link.syncMode == ExternalSyncMode.full.rawValue,
              let bookID = link.remoteBookID, let data = link.trackMapData,
              let map = try? JSONDecoder().decode(StorytellerTrackMap.self, from: data),
              let client = try? connection.makeClient() else { return }
        do {
            guard let position = try await client.position(bookID: bookID) else { return }
            evaluateOffer(position: position, map: map, audiobook: audiobook, audiobookID: id)
        } catch {
            logger.debug("Remote position check skipped: \(String(describing: error), privacy: .public)")
        }
    }

    func evaluateOffer(position: StorytellerPosition, map: StorytellerTrackMap, audiobook: Audiobook, audiobookID: UUID) {
        guard let link = audiobook.externalLink else { return }
        let localMs = max(
            link.lastAcknowledgedRemoteTimestampMs,
            audiobook.lastPlayedDate.map(ExternalLinkRepository.milliseconds) ?? 0,
            link.remoteOfferTimestampMs
        )
        guard position.timestamp > localMs else { return }
        let resolution = StorytellerPositionMapper(map: map).localSeconds(for: position.locator)
        guard let seconds = resolution.seconds else { return }
        let local = livePosition(audiobookID) ?? audiobook.currentTime
        guard abs(seconds - local) >= Self.offerThreshold else {
            // Same spot: remember it so it is never offered again.
            link.remoteOfferTimestampMs = position.timestamp
            try? context.save()
            return
        }
        offer = StorytellerRemoteOffer(
            audiobookID: audiobookID, bookTitle: audiobook.title ?? "this book",
            localSeconds: seconds, remoteTimestampMs: position.timestamp,
            isApproximate: { if case .approximate = resolution { return true } else { return false } }()
        )
    }

    /// The user chose to continue from Storyteller: seek (a user action) and remember the offer.
    func acceptOffer() {
        guard let offer else { return }
        self.offer = nil
        markOfferHandled(offer)
        if AudioManager.shared.currentAudiobook?.id == offer.audiobookID {
            AudioManager.shared.seek(to: offer.localSeconds)
        } else if let audiobook = fetchAudiobook(offer.audiobookID) {
            audiobook.currentTime = offer.localSeconds
            try? context.save()
        }
    }

    func dismissOffer() {
        guard let offer else { return }
        self.offer = nil
        markOfferHandled(offer)
    }

    private func markOfferHandled(_ offer: StorytellerRemoteOffer) {
        guard let link = fetchAudiobook(offer.audiobookID)?.externalLink else { return }
        link.remoteOfferTimestampMs = max(link.remoteOfferTimestampMs, offer.remoteTimestampMs)
        try? context.save()
    }

    private func fetchAudiobook(_ id: UUID) -> Audiobook? {
        let request = Audiobook.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        return try? context.fetch(request).first
    }
}

// MARK: - Delivery

/// Sends queued changes in order, per book, for the current account generation.
@MainActor
final class StorytellerSyncDeliverer {
    private let context: NSManagedObjectContext
    private let accounts: StorytellerAccountStore
    private let connection: StorytellerConnectionService
    private let logger = Logger(subsystem: "com.audara.app", category: "storyteller-sync")
    private var isRunning = false
    private(set) var nextRetryAt: Date?

    init(context: NSManagedObjectContext, accounts: StorytellerAccountStore, connection: StorytellerConnectionService) {
        self.context = context
        self.accounts = accounts
        self.connection = connection
    }

    static func retryDelay(attempts: Int32) -> TimeInterval {
        min(6 * 60 * 60, 60 * pow(2, Double(max(0, attempts - 1))))
    }

    private enum Outcome {
        case done
        /// Leave this book's later changes for the next pass (order must be preserved).
        case holdBook
    }

    func deliverPending(now: Date = Date()) async {
        guard !isRunning, accounts.isConnected else { return }
        isRunning = true
        defer { isRunning = false }

        let repository = ExternalLinkRepository(context: context)
        nextRetryAt = nil
        guard let pending = try? repository.deliverableMutations(accountGeneration: accounts.accountGeneration, now: now),
              !pending.isEmpty else {
            nextRetryAt = earliestRetry(repository)
            return
        }
        guard let client = try? connection.makeClient() else { return }

        var statuses: [StorytellerStatus]?
        var heldLinks = Set<NSManagedObjectID>()
        for mutation in pending {
            guard let link = mutation.link, !heldLinks.contains(link.objectID), !mutation.isDeleted else { continue }
            let outcome = await deliver(mutation, link: link, client: client, repository: repository,
                                        statuses: &statuses, now: now)
            if case .holdBook = outcome { heldLinks.insert(link.objectID) }
            try? context.save()
        }
        nextRetryAt = earliestRetry(repository)
    }

    private func deliver(
        _ mutation: ExternalSyncMutation,
        link: ExternalBookLink,
        client: StorytellerAPIClient,
        repository: ExternalLinkRepository,
        statuses: inout [StorytellerStatus]?,
        now: Date
    ) async -> Outcome {
        guard let id = mutation.id, let bookID = link.remoteBookID,
              let intent = ExternalSyncIntent(rawValue: mutation.intent ?? "") else { return .done }
        repository.markInFlight(mutation)
        try? context.save()

        do {
            switch intent {
            case .reading, .read:
                try await setStatus(intent == .read ? StorytellerStatus.readName : StorytellerStatus.readingName,
                                    onlyIfNotAlready: intent == .reading ? [StorytellerStatus.readingName, StorytellerStatus.readName] : [StorytellerStatus.readName],
                                    bookID: bookID, client: client, statuses: &statuses)
                try repository.acknowledge(mutationID: id)
                return .done

            case .progress, .completion, .restart:
                guard let data = link.trackMapData,
                      let map = try? JSONDecoder().decode(StorytellerTrackMap.self, from: data),
                      let locator = StorytellerPositionMapper(map: map)
                        .locator(forLocalSeconds: mutation.positionSeconds, completion: intent == .completion) else {
                    try repository.block(mutationID: id, reason: "mappingInvalid")
                    return .holdBook
                }
                if intent == .restart {
                    try await setStatus(StorytellerStatus.readingName, onlyIfNotAlready: [StorytellerStatus.readingName],
                                        bookID: bookID, client: client, statuses: &statuses)
                }
                let position = StorytellerPosition(locator: locator, timestamp: mutation.occurredAtMs)
                let result: StorytellerPositionWriteResult
                do {
                    result = try await client.updatePosition(bookID: bookID, position: position)
                } catch StorytellerAPIError.server(let status) where status == 500 {
                    // Posting to a deleted book returns 500; tell that apart from an outage.
                    do {
                        _ = try await client.book(id: bookID)
                    } catch StorytellerAPIError.notFound {
                        try repository.block(mutationID: id, reason: "bookRemoved")
                        return .holdBook
                    }
                    throw StorytellerAPIError.server(status: status)
                }
                switch result {
                case .accepted:
                    try repository.acknowledge(mutationID: id, remoteTimestampMs: mutation.occurredAtMs)
                    if intent == .completion {
                        // Only books in Reading/To read are auto-promoted at 98%; custom
                        // statuses (e.g. "Downloads") need an explicit Read.
                        try await setStatus(StorytellerStatus.readName, onlyIfNotAlready: [StorytellerStatus.readName],
                                            bookID: bookID, client: client, statuses: &statuses)
                    }
                case .superseded:
                    try repository.supersede(mutationID: id)
                    if let newer = try? await client.position(bookID: bookID), newer.timestamp > link.remoteOfferTimestampMs {
                        // Remembered so check-on-open can offer it; never written back.
                        link.remoteOfferPositionSeconds = StorytellerPositionMapper(map: map)
                            .localSeconds(for: newer.locator).seconds.map { NSNumber(value: $0) }
                    }
                }
                return .done
            }
        } catch let error as StorytellerAPIError where error.isTransient {
            let delay: TimeInterval
            if case .rateLimited(let retryAfter?) = error { delay = retryAfter } else { delay = Self.retryDelay(attempts: mutation.attempts) }
            try? repository.scheduleRetry(mutationID: id, at: now.addingTimeInterval(delay))
            return .holdBook
        } catch let error as StorytellerAPIError {
            let reason: String
            switch error {
            case .unauthorized: reason = "authenticationRequired"
            case .forbidden: reason = "permission"
            case .notFound: reason = "bookRemoved"
            default: reason = "rejected"
            }
            try? repository.block(mutationID: id, reason: reason)
            return .holdBook
        } catch StorytellerAccountError.accountChanged {
            try? repository.block(mutationID: id, reason: "accountChanged")
            return .holdBook
        } catch {
            logger.error("Storyteller delivery failed: \(String(describing: error), privacy: .public)")
            try? repository.block(mutationID: id, reason: "authenticationRequired")
            return .holdBook
        }
    }

    private func setStatus(
        _ name: String,
        onlyIfNotAlready skip: [String],
        bookID: String,
        client: StorytellerAPIClient,
        statuses: inout [StorytellerStatus]?
    ) async throws {
        if statuses == nil { statuses = try await client.statuses() }
        guard let target = statuses?.first(where: { $0.name == name }) else {
            throw StorytellerAPIError.notFound(message: "status \(name)")
        }
        let current = try await client.book(id: bookID).status?.name
        if let current, skip.contains(current) { return }
        try await client.setStatus(bookID: bookID, statusUUID: target.uuid)
    }

    private func earliestRetry(_ repository: ExternalLinkRepository) -> Date? {
        let request = ExternalSyncMutation.fetchRequest()
        request.predicate = NSPredicate(format: "state == %@ AND nextAttemptAt != nil", ExternalSyncMutationState.pending.rawValue)
        request.sortDescriptors = [NSSortDescriptor(key: "nextAttemptAt", ascending: true)]
        request.fetchLimit = 1
        return (try? context.fetch(request).first)?.nextAttemptAt
    }

    // MARK: - Status for the UI

    struct Summary: Equatable {
        var pending = 0
        var blockedReasons: [String: Int] = [:]
    }

    func summary() -> Summary {
        let request = ExternalSyncMutation.fetchRequest()
        let all = (try? context.fetch(request)) ?? []
        var summary = Summary()
        for mutation in all {
            if mutation.state == ExternalSyncMutationState.blocked.rawValue {
                summary.blockedReasons[mutation.blockedReason ?? "unknown", default: 0] += 1
            } else {
                summary.pending += 1
            }
        }
        return summary
    }
}
