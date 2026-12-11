//
//  PinePodsSync.swift
//  Audara
//
//  Two-way sync of play position and played state between Audara's own podcast library and a
//  linked PinePods account (PP-1).
//
//  Local changes are captured without instrumenting playback: the bridge watches the view
//  context for updated episodes whose `currentTime` or `isPlayed` changed (every writer goes
//  through that context, including Watch-driven and background merges) and flags the episode's
//  link `needsPush`. The engine later reconciles with the server using a three-way merge against
//  the last state both sides agreed on, and pushes what is left.
//

import Combine
import CoreData
import Foundation
import os
import UIKit

// MARK: - Merge (pure)

/// What one side believes about an episode. `position` only matters while `played` is false:
/// Audara zeroes the position when an episode is marked played, PinePods sets it to the full
/// length, so "played" is compared as its own dimension.
struct PinePodsPlayState: Equatable {
    var played: Bool
    var position: Double

    /// Positions within this many seconds count as the same spot.
    static let tolerance: Double = 2

    func matches(_ other: PinePodsPlayState) -> Bool {
        played == other.played && (played || abs(position - other.position) <= Self.tolerance)
    }

    var isDefault: Bool { !played && position <= Self.tolerance }

    static func remote(_ record: PinePodsEpisodeRecord) -> PinePodsPlayState {
        record.completed
            ? PinePodsPlayState(played: true, position: 0)
            : PinePodsPlayState(played: false, position: max(0, record.listenDuration ?? 0))
    }
}

/// Where the episode is in the player right now.
enum PinePodsPlaybackContext: Equatable {
    case idle
    /// Loaded in the player but not playing.
    case loaded
    case playing
}

enum PinePodsMergeDecision: Equatable {
    /// Both sides agree; record the agreement as the new baseline.
    case inSync
    case applyRemote
    case pushLocal
    /// Cannot be applied safely right now (the episode is in the player); try again later.
    case deferred
}

enum PinePodsMerger {
    /// `base` is the last state both sides agreed on (nil before the first sync).
    static func decide(
        base: PinePodsPlayState?,
        local: PinePodsPlayState,
        remote: PinePodsPlayState,
        localChangedAt: Date?,
        remoteChangedAt: Date?,
        playback: PinePodsPlaybackContext
    ) -> PinePodsMergeDecision {
        if local.matches(remote) { return .inSync }

        var localChanged = true
        var decision: PinePodsMergeDecision
        if let base {
            localChanged = !local.matches(base)
            let remoteChanged = !remote.matches(base)
            switch (localChanged, remoteChanged) {
            case (false, false): return .inSync
            case (true, false): decision = .pushLocal
            case (false, true): decision = .applyRemote
            case (true, true):
                // Newer wins. Without a server date there is nothing to prefer, so local wins.
                if let remoteChangedAt, remoteChangedAt > (localChangedAt ?? .distantPast) {
                    decision = .applyRemote
                } else {
                    decision = .pushLocal
                }
            }
        } else if local.played != remote.played {
            // First sync: played if either side is played.
            decision = remote.played ? .applyRemote : .pushLocal
        } else {
            // First sync, both unplayed: the larger position.
            decision = remote.position > local.position ? .applyRemote : .pushLocal
        }

        guard decision == .applyRemote else { return decision }
        switch playback {
        case .idle:
            return .applyRemote
        case .playing:
            // Never move the episode being listened to; the listener's spot is the truth.
            return localChanged ? .pushLocal : .deferred
        case .loaded:
            // A paused episode can be moved with a seek (and un-played first if need be). Marking it
            // played would delete the file under the player, so that waits until it is unloaded.
            return remote.played ? .deferred : .applyRemote
        }
    }
}

enum PinePodsPushOperation: Equatable {
    case markCompleted
    case markUncompleted
    case recordListen(seconds: Double)
}

enum PinePodsPushPlan {
    /// `remotePlayed`: whether the server currently has the episode as completed (as far as known).
    static func operations(local: PinePodsPlayState, remotePlayed: Bool) -> [PinePodsPushOperation] {
        if local.played { return [.markCompleted] }
        var operations: [PinePodsPushOperation] = []
        if remotePlayed { operations.append(.markUncompleted) }
        // After "uncompleted" the server's position is 0, so only a real position needs sending.
        if !remotePlayed || local.position > 0 {
            operations.append(.recordListen(seconds: local.position))
        }
        return operations
    }
}

// MARK: - Apply guard

/// Changes the sync itself writes to episodes must not be mistaken for the listener's changes.
@MainActor
enum PinePodsApplyGuard {
    private(set) static var depth = 0
    static var isActive: Bool { depth > 0 }

    static func run<T>(in context: NSManagedObjectContext, _ body: () throws -> T) rethrows -> T {
        depth += 1
        defer {
            // Deliver the change notification while the guard is still up.
            context.processPendingChanges()
            depth -= 1
        }
        return try body()
    }
}

// MARK: - Engine

@MainActor
final class PinePodsSyncEngine {
    enum Mode {
        /// Shows + history, then pending pushes.
        case incremental
        /// As incremental, plus a full per-show pass regardless of when it last ran.
        case full
        /// Pending pushes only (while something is playing).
        case pushOnly
    }

    struct Outcome: Equatable {
        var applied = 0
        var pushed = 0
        var failed = false
        var needsAttention = false
    }

    static let fullPassInterval: TimeInterval = 6 * 60 * 60
    static let unresolvedRetryInterval: TimeInterval = 24 * 60 * 60
    static let seedWindow: TimeInterval = 30 * 24 * 60 * 60

    private let logger = Logger(subsystem: "com.audara.app", category: "pinepods-sync")
    let context: NSManagedObjectContext
    let accounts: PinePodsAccountStore
    let connection: PinePodsConnectionService
    private let repository: PinePodsLinkRepository
    private(set) var isRunning = false
    private(set) var nextRetryAt: Date?
    /// The server's state for episodes seen earlier in this pass, so a push need not ask again.
    private var remoteSeenThisPass: [NSManagedObjectID: PinePodsPlayState] = [:]

    var now: () -> Date = Date.init
    var playbackContext: (UUID) -> PinePodsPlaybackContext = { id in
        let audio = AudioManager.shared
        guard let episode = audio.currentPlayable as? Episode, episode.id == id else { return .idle }
        return audio.isPlaying ? .playing : .loaded
    }
    var livePosition: (UUID) -> Double? = { id in
        (AudioManager.shared.currentPlayable as? Episode)?.id == id ? AudioManager.shared.currentTime : nil
    }
    var seekLoaded: (Double) -> Void = { AudioManager.shared.seek(to: $0) }
    private lazy var podcastService = PodcastService(persistenceController: .shared)
    lazy var markPlayed: (Episode) throws -> Void = { [unowned self] in try self.podcastService.markAsPlayed($0) }
    lazy var markUnplayed: (Episode) throws -> Void = { [unowned self] in try self.podcastService.markAsUnplayed($0) }
    var episodeChanged: () -> Void = { SmartPlaylistInvalidationCenter.notifyFromAnyThread(.episodePlaybackProgress) }

    init(context: NSManagedObjectContext, accounts: PinePodsAccountStore, connection: PinePodsConnectionService) {
        self.context = context
        self.accounts = accounts
        self.connection = connection
        self.repository = PinePodsLinkRepository(context: context)
    }

    static func retryDelay(attempts: Int32) -> TimeInterval {
        min(6 * 60 * 60, 60 * pow(2, Double(max(0, attempts - 1))))
    }

    // MARK: Entry point

    @discardableResult
    func sync(mode: Mode, ignoreBackoff: Bool = false) async -> Outcome {
        var outcome = Outcome()
        guard !isRunning, let account = accounts.account,
              let client = try? connection.makeClient() else { return outcome }
        isRunning = true
        defer { isRunning = false }
        nextRetryAt = nil
        remoteSeenThisPass.removeAll()

        do {
            if mode != .pushOnly {
                try await syncShows(client, connectionID: account.connectionID)
                outcome.applied += try await pullHistory(client, connectionID: account.connectionID)
                outcome.applied += try await fullPasses(client, connectionID: account.connectionID, force: mode == .full)
            }
            outcome.pushed = try await pushPending(client, connectionID: account.connectionID, ignoreBackoff: ignoreBackoff)
            accounts.needsAttention = false
            accounts.lastSyncAt = now()
        } catch let error as PinePodsAPIError {
            outcome.failed = true
            if error.isAuthentication {
                accounts.needsAttention = true
                outcome.needsAttention = true
            } else {
                logger.info("PinePods sync paused: \(PinePodsRedactor.redact(String(describing: error)), privacy: .public)")
            }
        } catch {
            outcome.failed = true
            logger.error("PinePods sync failed: \(PinePodsRedactor.redact(String(describing: error)), privacy: .public)")
        }
        if context.hasChanges { try? context.save() }
        nextRetryAt = earliestRetry(connectionID: account.connectionID)
        return outcome
    }

    // MARK: Shows

    private func syncShows(_ client: PinePodsAPIClient, connectionID: String) async throws {
        let pods = try await client.returnPods()
        let request = Podcast.fetchRequest()
        let local = ((try? context.fetch(request)) ?? []).map {
            PinePodsShowMatcher.LocalShow(id: $0.objectID, feedURL: $0.feedURL ?? "")
        }
        let matches = PinePodsShowMatcher.match(remote: pods, local: local)
        repository.applyShowMatches(matches, connectionID: connectionID)
        accounts.remoteShowCount = pods.count
        if context.hasChanges { try? context.save() }
    }

    // MARK: Pull

    /// Incremental pull: one `user_history` call. Returns how many local episodes changed.
    private func pullHistory(_ client: PinePodsAPIClient, connectionID: String) async throws -> Int {
        let records = try await client.userHistory()
        var urlMatches: [String: Episode] = [:]
        for episode in repository.episodes(audioURLs: records.compactMap(\.audioURL), connectionID: connectionID) {
            if let url = episode.enclosureURL { urlMatches[url] = episode }
        }

        // Records whose audio URL differs from the feed's: try title and day within the same show.
        var showIndexes: [String: PinePodsEpisodeIndex] = [:]
        let linkedShows = repository.podcastLinks(connectionID: connectionID).compactMap(\.podcast)
        var applied = 0
        for record in records {
            var episode = record.audioURL.flatMap { urlMatches[$0] }
            if episode == nil, let name = record.podcastName {
                let key = PinePodsNormalizer.titleKey(name)
                if showIndexes[key] == nil, let show = linkedShows.first(where: { PinePodsNormalizer.titleKey($0.title) == key }) {
                    showIndexes[key] = PinePodsEpisodeIndex(episodes: repository.linkedEpisodes(show))
                }
                episode = showIndexes[key]?.match(record)
            }
            guard let episode else { continue }
            if reconcile(record, episode: episode, connectionID: connectionID).applied { applied += 1 }
        }
        if context.hasChanges { try? context.save() }
        return applied
    }

    /// Per linked show: in-progress and completed episodes, paged. Runs when a show has not
    /// had a pass for six hours (or when forced), plus a one-time upload of local history.
    private func fullPasses(_ client: PinePodsAPIClient, connectionID: String, force: Bool) async throws -> Int {
        var applied = 0
        let current = now()
        for showLink in repository.podcastLinks(connectionID: connectionID) {
            guard let podcast = showLink.podcast else { continue }
            if !force, let last = showLink.lastFullSyncAt, current.timeIntervalSince(last) < Self.fullPassInterval { continue }
            let firstPass = showLink.lastFullSyncAt == nil
            let index = PinePodsEpisodeIndex(episodes: repository.linkedEpisodes(podcast))

            for filter in [PinePodsEpisodeFilter.inProgress, .completed] {
                var offset = 0
                for _ in 0..<50 {
                    let page = try await client.podcastEpisodes(podcastID: showLink.remotePodcastID, limit: 100, offset: offset, filter: filter)
                    for record in page.episodes {
                        guard let episode = index.match(record) else { continue }
                        if reconcile(record, episode: episode, connectionID: connectionID).applied { applied += 1 }
                    }
                    offset += page.episodes.count
                    if page.episodes.count < 100 || offset >= (page.total ?? .max) { break }
                }
            }
            if firstPass { seedLocalHistory(of: podcast, connectionID: connectionID) }
            showLink.lastFullSyncAt = current
            if context.hasChanges { try? context.save() }
        }
        return applied
    }

    /// First time a show is linked: episodes already in progress (or recently finished) in
    /// Audara that the server has no record of are queued for upload.
    private func seedLocalHistory(of podcast: Podcast, connectionID: String) {
        let cutoff = now().addingTimeInterval(-Self.seedWindow)
        var queued = 0
        for episode in repository.linkedEpisodes(podcast) where episode.pinepodsLink == nil {
            let inProgress = !episode.isPlayed && episode.currentTime > PinePodsPlayState.tolerance
            let recentlyPlayed = episode.isPlayed && (episode.playedDate ?? .distantPast) > cutoff
            guard inProgress || recentlyPlayed, queued < 100 else { continue }
            let link = repository.episodeLink(for: episode, connectionID: connectionID)
            link.needsPush = true
            link.localChangedAt = episode.playedDate ?? now()
            queued += 1
        }
    }

    // MARK: Reconcile one episode

    struct ReconcileResult: Equatable {
        var decision: PinePodsMergeDecision?
        /// The local episode was changed.
        var applied = false
    }

    /// Applies the merge decision for one server record.
    @discardableResult
    func reconcile(_ record: PinePodsEpisodeRecord, episode: Episode, connectionID: String) -> ReconcileResult {
        let remote = PinePodsPlayState.remote(record)
        let local = localState(of: episode)
        remoteSeenThisPass[episode.objectID] = remote
        var link = episode.pinepodsLink
        if link == nil {
            // Nothing to say on either side: keep the library link-free.
            if local.isDefault && remote.isDefault { return ReconcileResult(decision: nil) }
            link = repository.episodeLink(for: episode, connectionID: connectionID)
        }
        guard let link else { return ReconcileResult(decision: nil) }
        if link.remoteEpisodeID != record.episodeID {
            link.remoteEpisodeID = record.episodeID
            link.hasSyncedBaseline = false
        }
        link.connectionID = connectionID

        let base = link.hasSyncedBaseline ? PinePodsPlayState(played: link.syncedPlayed, position: link.syncedPosition) : nil
        let decision = PinePodsMerger.decide(
            base: base, local: local, remote: remote,
            localChangedAt: link.localChangedAt, remoteChangedAt: record.listenDate,
            playback: episode.id.map(playbackContext) ?? .idle
        )
        switch decision {
        case .inSync:
            setBaseline(link, to: remote)
            link.needsPush = false
            return ReconcileResult(decision: decision)
        case .applyRemote:
            let duration = record.duration ?? episode.duration
            guard apply(remote, to: episode, duration: duration) else { return ReconcileResult(decision: .deferred) }
            setBaseline(link, to: remote)
            link.needsPush = false
            return ReconcileResult(decision: decision, applied: true)
        case .pushLocal:
            if !link.needsPush { link.localChangedAt = link.localChangedAt ?? now() }
            link.needsPush = true
            return ReconcileResult(decision: decision)
        case .deferred:
            return ReconcileResult(decision: decision)
        }
    }

    private func setBaseline(_ link: PinePodsEpisodeLink, to state: PinePodsPlayState) {
        link.syncedPlayed = state.played
        link.syncedPosition = state.played ? 0 : state.position
        link.hasSyncedBaseline = true
        link.lastSyncedAt = now()
        link.pushAttempts = 0
        link.nextPushAttemptAt = nil
    }

    func localState(of episode: Episode) -> PinePodsPlayState {
        if episode.isPlayed { return PinePodsPlayState(played: true, position: 0) }
        let live = episode.id.flatMap(livePosition)
        return PinePodsPlayState(played: false, position: max(0, live ?? episode.currentTime))
    }

    // MARK: Apply remote to local

    /// Writes the server's state into the local episode through the services that own the
    /// side effects (download cleanup, Watch and playlist refresh), under the apply guard.
    private func apply(_ remote: PinePodsPlayState, to episode: Episode, duration: Double) -> Bool {
        do {
            try PinePodsApplyGuard.run(in: context) {
                if remote.played {
                    if !episode.isPlayed { try markPlayed(episode) }
                } else {
                    if episode.isPlayed { try markUnplayed(episode) }
                    let ceiling = duration > 0 ? duration : remote.position
                    let position = min(max(0, remote.position), ceiling)
                    episode.currentTime = position
                    if let id = episode.id, playbackContext(id) == .loaded { seekLoaded(position) }
                    episodeChanged()
                }
                if context.hasChanges { try context.save() }
            }
            return true
        } catch {
            logger.error("Could not apply PinePods state: \(String(describing: error), privacy: .public)")
            context.rollback()
            return false
        }
    }

    // MARK: Push

    private func pushPending(_ client: PinePodsAPIClient, connectionID: String, ignoreBackoff: Bool) async throws -> Int {
        let current = now()
        let request = PinePodsEpisodeLink.fetchRequest()
        request.predicate = NSPredicate(format: "connectionID == %@ AND needsPush == YES", connectionID)
        request.sortDescriptors = [NSSortDescriptor(key: "localChangedAt", ascending: true)]
        let links = (try? context.fetch(request)) ?? []
        var pushed = 0

        for link in links {
            if link.isDeleted { continue }
            guard let episode = link.episode else { context.delete(link); continue }
            if !(ignoreBackoff && link.remoteEpisodeID != 0), let due = link.nextPushAttemptAt, due > current { continue }

            do {
                if link.remoteEpisodeID == 0 {
                    guard try await resolve(link, episode: episode, client: client, now: current) else { continue }
                }
                // Without a baseline the server's state is unknown: fetch it and merge first.
                if !link.hasSyncedBaseline && remoteSeenThisPass[episode.objectID] == nil {
                    let record = try await client.episodeMetadata(episodeID: link.remoteEpisodeID)
                    let result = reconcile(record, episode: episode, connectionID: connectionID)
                    if result.decision != .pushLocal { if context.hasChanges { try? context.save() }; continue }
                }
                if try await push(link, episode: episode, client: client) { pushed += 1 }
            } catch PinePodsAPIError.notFound {
                // The server no longer has this episode; a later change re-resolves it.
                context.delete(link)
            } catch let error as PinePodsAPIError where error.isTransient {
                link.pushAttempts += 1
                link.nextPushAttemptAt = current.addingTimeInterval(Self.retryDelay(attempts: link.pushAttempts))
                if context.hasChanges { try? context.save() }
                throw error
            } catch let error as PinePodsAPIError where error.isAuthentication {
                throw error
            } catch {
                link.pushAttempts += 1
                link.nextPushAttemptAt = current.addingTimeInterval(Self.retryDelay(attempts: link.pushAttempts))
            }
            if context.hasChanges { try? context.save() }
        }
        return pushed
    }

    /// Sends one episode's state. Returns true when something was sent.
    private func push(_ link: PinePodsEpisodeLink, episode: Episode, client: PinePodsAPIClient) async throws -> Bool {
        let sent = localState(of: episode)
        let base = link.hasSyncedBaseline ? PinePodsPlayState(played: link.syncedPlayed, position: link.syncedPosition) : nil
        if let base, sent.matches(base) {
            link.needsPush = false
            return false
        }
        let duration: Double? = episode.duration > 0 ? episode.duration : nil
        let id = link.remoteEpisodeID
        let remotePlayed = base?.played ?? remoteSeenThisPass[episode.objectID]?.played ?? false
        for operation in PinePodsPushPlan.operations(local: sent, remotePlayed: remotePlayed) {
            switch operation {
            case .markCompleted: try await client.markEpisodeCompleted(episodeID: id)
            case .markUncompleted: try await client.markEpisodeUncompleted(episodeID: id)
            case .recordListen(let seconds): try await client.recordListenDuration(episodeID: id, seconds: seconds, episodeDuration: duration)
            }
        }
        guard !link.isDeleted else { return true }
        setBaseline(link, to: sent)
        // The listener may have moved on while the request was in flight.
        link.needsPush = !localState(of: episode).matches(sent)
        return true
    }

    /// Finds the server's ID for a local episode: exact audio URL first, then a title search
    /// within the show. A miss is retried no sooner than a day later.
    private func resolve(_ link: PinePodsEpisodeLink, episode: Episode, client: PinePodsAPIClient, now current: Date) async throws -> Bool {
        if let url = episode.enclosureURL, let id = try await client.episodeID(forAudioURL: url) {
            link.remoteEpisodeID = id
            link.hasSyncedBaseline = false
            return true
        }
        if let remoteShow = episode.podcast?.pinepodsLink?.remotePodcastID, remoteShow != 0, let title = episode.title {
            let page = try await client.podcastEpisodes(podcastID: remoteShow, limit: 25, offset: 0, filter: .all, search: title)
            let index = PinePodsEpisodeIndex(episodes: [episode])
            if let record = page.episodes.first(where: { index.match($0) != nil }) {
                link.remoteEpisodeID = record.episodeID
                link.hasSyncedBaseline = false
                return true
            }
        }
        link.nextPushAttemptAt = current.addingTimeInterval(Self.unresolvedRetryInterval)
        return false
    }

    private func earliestRetry(connectionID: String) -> Date? {
        let request = PinePodsEpisodeLink.fetchRequest()
        request.predicate = NSPredicate(format: "connectionID == %@ AND needsPush == YES AND remoteEpisodeID != 0 AND nextPushAttemptAt != nil", connectionID)
        request.sortDescriptors = [NSSortDescriptor(key: "nextPushAttemptAt", ascending: true)]
        request.fetchLimit = 1
        return (try? context.fetch(request).first)?.nextPushAttemptAt
    }

    // MARK: Before playback

    /// A linked episode is about to play: take a newer spot from the server if there is one.
    /// Bounded by `timeout`; any failure leaves playback untouched.
    func checkBeforePlaying(_ episode: Episode, timeout: TimeInterval = 2) async {
        guard let account = accounts.account, !accounts.needsAttention,
              episode.podcast?.pinepodsLink?.connectionID == account.connectionID,
              let id = episode.id, playbackContext(id) != .playing,
              let client = try? connection.makeClient() else { return }
        let knownID = episode.pinepodsLink?.remoteEpisodeID ?? 0
        let audioURL = episode.enclosureURL
        let record: PinePodsEpisodeRecord? = try? await withTimeout(timeout) {
            var remoteID = knownID
            if remoteID == 0, let audioURL { remoteID = try await client.episodeID(forAudioURL: audioURL) ?? 0 }
            guard remoteID != 0 else { return nil }
            return try await client.episodeMetadata(episodeID: remoteID)
        }
        guard let record, !episode.isDeleted, playbackContext(id) != .playing else { return }
        reconcile(record, episode: episode, connectionID: account.connectionID)
        if context.hasChanges { try? context.save() }
    }
}

/// Runs `operation`, throwing `CancellationError` if it takes longer than `seconds`.
func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw CancellationError()
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw CancellationError() }
        return first
    }
}

// MARK: - Bridge

/// Status for the settings screen.
struct PinePodsSyncStatus: Equatable {
    var isConnected = false
    var isSyncing = false
    var needsAttention = false
    var lastSyncAt: Date?
    var pendingChanges = 0
    var matchedShows = 0
    var remoteShows = 0
}

@MainActor
final class PinePodsSyncBridge: ObservableObject {
    static let shared = PinePodsSyncBridge()

    @Published private(set) var status = PinePodsSyncStatus()

    /// While playing, saves arrive every few seconds; pushes are batched to this cadence.
    static let playingDeliveryInterval: TimeInterval = 15
    static let restDeliveryInterval: TimeInterval = 2
    static let foregroundThrottle: TimeInterval = 60

    private let context: NSManagedObjectContext
    let accounts: PinePodsAccountStore
    let connection: PinePodsConnectionService
    let engine: PinePodsSyncEngine
    /// Ad skipping (PP-2): download source, marks, and the periodic re-checks.
    private(set) lazy var adSkip = PinePodsAdSkipCoordinator(context: context, accounts: accounts, connection: connection)
    private let repository: PinePodsLinkRepository
    private var observer: NSObjectProtocol?
    private var networkCancellable: AnyCancellable?
    private var activeConnectionID: String?
    private var changedEpisodes = Set<NSManagedObjectID>()
    private var flushTask: Task<Void, Never>?
    private var deliveryTask: Task<Void, Never>?
    private var deliveryDueAt: Date?
    private var lastPullAt: Date?
    /// Test hook: whether the given episode is playing right now.
    var isPlaying: (UUID) -> Bool = { id in
        AudioManager.shared.isPlaying && (AudioManager.shared.currentPlayable as? Episode)?.id == id
    }

    init(
        context: NSManagedObjectContext = PersistenceController.shared.viewContext,
        accounts: PinePodsAccountStore = .shared,
        connection: PinePodsConnectionService = PinePodsConnectionService()
    ) {
        self.context = context
        self.accounts = accounts
        self.connection = connection
        self.engine = PinePodsSyncEngine(context: context, accounts: accounts, connection: connection)
        self.repository = PinePodsLinkRepository(context: context)
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: Lifecycle

    /// Called at startup and whenever the account changes. Does nothing without an account.
    func activate() {
        activeConnectionID = accounts.account?.connectionID
        guard activeConnectionID != nil else {
            stopObserving()
            refreshStatus()
            return
        }
        startObserving()
        adSkip.activate()
        refreshStatus()
    }

    func didConnect(previous: PinePodsAccount?, account: PinePodsAccount) {
        if let previous, previous.connectionID != account.connectionID {
            if previous.serverURL == account.serverURL && previous.userID == account.userID {
                repository.restamp(from: previous.connectionID, to: account.connectionID)
            } else {
                repository.deleteAllLinks(exceptConnectionID: account.connectionID)
            }
            try? context.save()
        }
        activate()
        Task { await syncNow(full: true) }
    }

    /// Disconnect: stop everything, then delete the (pure sync-state) link rows.
    func didSignOut() {
        deliveryTask?.cancel()
        deliveryTask = nil
        deliveryDueAt = nil
        flushTask?.cancel()
        changedEpisodes.removeAll()
        activeConnectionID = nil
        stopObserving()
        repository.deleteAllLinks()
        if context.hasChanges { try? context.save() }
        lastPullAt = nil
        adSkip.deactivate()
        refreshStatus()
    }

    private func startObserving() {
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: .NSManagedObjectContextObjectsDidChange, object: context, queue: nil
            ) { [weak self] notification in
                // The view context posts synchronously on the main thread. Anything else is not
                // for us (and a stale registration must never trap).
                guard let self, Thread.isMainThread else { return }
                MainActor.assumeIsolated { self.contextDidChange(notification) }
            }
        }
        if networkCancellable == nil {
            networkCancellable = NetworkMonitor.shared.$isConnected
                .dropFirst()
                .removeDuplicates()
                .filter { $0 }
                .sink { [weak self] _ in
                    Task { @MainActor in self?.scheduleDelivery(after: 3) }
                }
        }
    }

    private func stopObserving() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        networkCancellable = nil
    }

    // MARK: Local change capture

    /// Runs on every view-context change, including playback saves: keep it trivial.
    func contextDidChange(_ notification: Notification) {
        guard activeConnectionID != nil, !PinePodsApplyGuard.isActive,
              let updated = notification.userInfo?[NSUpdatedObjectsKey] as? Set<NSManagedObject>,
              !updated.isEmpty else { return }
        var found = false
        for object in updated {
            guard let episode = object as? Episode else { continue }
            let keys = episode.changedValuesForCurrentEvent().keys
            if keys.contains("currentTime") || keys.contains("isPlayed") {
                changedEpisodes.insert(episode.objectID)
                found = true
            }
        }
        guard found, flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.flushChangedEpisodes()
        }
    }

    /// Flags the changed episodes of linked shows for upload.
    func flushChangedEpisodes() {
        flushTask = nil
        let ids = changedEpisodes
        changedEpisodes.removeAll()
        guard let connectionID = activeConnectionID, !ids.isEmpty else { return }

        let current = Date()
        var playing = false
        var flagged = false
        for id in ids {
            guard let episode = try? context.existingObject(with: id) as? Episode, !episode.isDeleted,
                  episode.podcast?.pinepodsLink?.connectionID == connectionID else { continue }
            let link = repository.episodeLink(for: episode, connectionID: connectionID)
            if link.hasSyncedBaseline {
                let base = PinePodsPlayState(played: link.syncedPlayed, position: link.syncedPosition)
                if engine.localState(of: episode).matches(base) {
                    // Back at the agreed state (or just written by the sync itself): nothing to send.
                    link.needsPush = false
                    continue
                }
            }
            link.needsPush = true
            link.localChangedAt = current
            flagged = true
            if let episodeID = episode.id, isPlaying(episodeID) { playing = true }
        }
        if context.hasChanges { try? context.save() }
        guard flagged else { return }
        refreshStatus()
        scheduleDelivery(after: playing ? Self.playingDeliveryInterval : Self.restDeliveryInterval)
    }

    // MARK: Delivery scheduling

    /// Coalesces requests: delivery runs at the earliest requested time.
    func scheduleDelivery(after delay: TimeInterval) {
        guard accounts.isConnected else { return }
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

    /// Pushes pending changes (and, when nothing is playing, reconciles first).
    func deliverNow() async {
        guard accounts.isConnected, !accounts.needsAttention else { return }
        let somethingPlaying = AudioManager.shared.isPlaying
        await run(mode: somethingPlaying ? .pushOnly : .incremental)
    }

    /// Leaving the foreground: ask iOS for a little time to send pending changes now.
    func deliverWithBackgroundTime() {
        guard accounts.isConnected else { return }
        var taskID = UIBackgroundTaskIdentifier.invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "PinePodsSync") {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
        Task {
            if !accounts.needsAttention { await run(mode: .pushOnly) }
            if taskID != .invalid { UIApplication.shared.endBackgroundTask(taskID) }
        }
    }

    // MARK: Pulling

    /// App came forward (or pull-to-refresh finished): reconcile with the server, at most once a minute.
    func foregroundSync(force: Bool = false) {
        guard accounts.isConnected, !accounts.needsAttention else { return }
        if !force, let last = lastPullAt, Date().timeIntervalSince(last) < Self.foregroundThrottle { return }
        Task { await run(mode: .incremental) }
    }

    /// "Sync Now": a full pass, retrying anything waiting on backoff.
    func syncNow(full: Bool = true) async {
        guard accounts.isConnected else { return }
        await run(mode: full ? .full : .incremental, ignoreBackoff: true)
    }

    /// A linked episode is about to play and is not already playing.
    func checkBeforePlaying(_ episode: Episode) async {
        await engine.checkBeforePlaying(episode)
        refreshStatus()
    }

    private func run(mode: PinePodsSyncEngine.Mode, ignoreBackoff: Bool = false) async {
        guard !engine.isRunning else {
            // Someone else is mid-sync; make sure the latest changes still go out afterwards.
            scheduleDelivery(after: 5)
            return
        }
        if mode != .pushOnly { lastPullAt = Date() }
        status.isSyncing = true
        let outcome = await engine.sync(mode: mode, ignoreBackoff: ignoreBackoff)
        status.isSyncing = false
        refreshStatus()
        await adSkip.syncDidFinish(pulled: mode != .pushOnly)
        if let next = engine.nextRetryAt, !outcome.needsAttention {
            scheduleDelivery(after: max(5, next.timeIntervalSinceNow))
        }
    }

    // MARK: Status

    func refreshStatus() {
        guard let account = accounts.account else {
            status = PinePodsSyncStatus()
            return
        }
        status.isConnected = true
        status.needsAttention = accounts.needsAttention
        status.lastSyncAt = accounts.lastSyncAt
        status.pendingChanges = repository.pendingCount(connectionID: account.connectionID)
        status.matchedShows = repository.matchedShowCount(connectionID: account.connectionID)
        status.remoteShows = accounts.remoteShowCount
    }
}
