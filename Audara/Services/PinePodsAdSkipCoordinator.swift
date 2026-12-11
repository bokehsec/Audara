//
//  PinePodsAdSkipCoordinator.swift
//  Audara
//
//  Ad skipping with a linked PinePods server (PP-2).
//
//  PinePods transcribes an episode it has downloaded and marks the ad ranges. Many shows insert
//  different ads on every download, so the marks fit only the server's copy of the file. For
//  shows the listener wants ads skipped, Audara therefore downloads the SERVER'S copy, keeps the
//  marks with the episode and jumps over them during playback (`AdSkipController` in
//  `AudioManager`). A local file that is not the analysed copy plays normally.
//
//  Downloads never wait on this feature when the server cannot be reached: every failure falls
//  back to the publisher's file at once.
//

import Combine
import CoreData
import Foundation
import os
import UIKit

/// Where a podcast download should come from.
enum PinePodsAdSkipSource: Equatable {
    /// The publisher's file, as before.
    case publisher
    /// The server's downloaded copy. The URL carries the API key: pass it straight to the
    /// download task; never log or store it.
    case server(URL)
    /// Not decided yet; the download manager defers the episode and is told when to retry.
    case waiting
}

@MainActor
final class PinePodsAdSkipCoordinator: ObservableObject {
    static var shared: PinePodsAdSkipCoordinator { PinePodsSyncBridge.shared.adSkip }

    /// How long the server may take to answer the availability check.
    static let availabilityTimeout: TimeInterval = 8
    static let marksTimeout: TimeInterval = 15
    /// How often the loop wakes while the app is active and something is pending.
    static let loopInterval: TimeInterval = 60
    static let waitingRecheckInterval: TimeInterval = 90
    /// An automatic download waits this long for the server's copy, then uses the publisher's.
    static let waitingGiveUp: TimeInterval = 20 * 60
    static let marksRecheckInterval: TimeInterval = 120
    static let marksGiveUp: TimeInterval = 24 * 60 * 60
    /// After the server fails to answer, new downloads skip it for this long.
    static let unreachableBackoff: TimeInterval = 60
    static let aiStatusInterval: TimeInterval = 10 * 60

    /// Settings: the master "Skip Ads" switch (default off; see `migrateIfNeeded`).
    static let masterSwitchKey = "pinepods_skip_ads_master_v1"
    /// Settings: identifiers of the chosen playlists (`PinePodsPlaylistLookup.identifier`), in the
    /// order they were chosen.
    static let chosenPlaylistsKey = "pinepods_skip_ads_playlists_v1"
    /// Settings: "Check up to N episodes per playlist".
    static let playlistLimitKey = "pinepods_skip_ads_playlist_limit_v1"
    /// Set once the one-time move from the old "Skip ads in On Deck" switch has run.
    static let migrationKey = "pinepods_skip_ads_model_migrated_v1"
    /// Set once "Start with On Deck?" has been asked.
    static let startPromptKey = "pinepods_skip_ads_start_prompt_v1"
    /// The retired switch, read once by the migration and then removed.
    static let legacyOnDeckKey = "pinepods_skip_ads_in_on_deck_v1"
    static let onDeckIdentifier = PinePodsPlaylistLookup.systemPrefix + SmartPlaylistSystemKey.onDeck.rawValue
    static let playlistLimitChoices = [5, 15, 30, 50]
    static let defaultPlaylistLimit = 15
    /// Upgrade pass limit: a few downloads at a time.
    static let upgradeConcurrency = 3
    /// The pass looks at an episode at most this often (unless forced), and a failed
    /// replacement download is retried no sooner than `upgradeRetryInterval`.
    static let upgradeCheckInterval: TimeInterval = 60
    static let upgradeRetryInterval: TimeInterval = 10 * 60
    /// The cached playlist coverage is re-read when older than this.
    static let coverageCacheMaxAge: TimeInterval = 30

    /// Bumped when switches, availability, marks or upgrade state change, so menus and badges
    /// refresh.
    @Published private(set) var revision = 0 {
        didSet { badgeCache.removeAll() }
    }

    let context: NSManagedObjectContext
    let accounts: PinePodsAccountStore
    let connection: PinePodsConnectionService
    private let repository: PinePodsLinkRepository
    private let logger = Logger(subsystem: "com.audara.app", category: "pinepods-adskip")

    // Seams for tests.
    var now: () -> Date = Date.init
    var isNetworkAvailable: () -> Bool = { NetworkMonitor.shared.isConnected }
    var isAppActive: () -> Bool = { UIApplication.shared.applicationState == .active }
    /// Tells the download manager a deferred episode can be retried.
    var resumeDownload: (UUID) -> Void = { PodcastDownloadManager.shared.resumeAdSkipDeferredDownload($0) }
    /// Tells the player the usable ranges may have changed.
    var playbackRangesChanged: () -> Void = { AudioManager.shared.refreshAdSkipRanges() }
    /// Tells the Watch the usable ranges may have changed (PP-3).
    var watchRangesChanged: () -> Void = { WatchAdRangesSync.rangesChanged() }
    var defaults: UserDefaults = .standard
    /// A playlist's unplayed episodes in its own display order, by identifier; nil when the
    /// playlist no longer exists.
    var playlistEpisodesProvider: (String) -> [Episode]? = { _ in nil }
    /// Every playlist, built-in first (for the pickers).
    var playlistChoicesProvider: () -> [PinePodsPlaylistChoice] = { [] }
    /// The episode loaded in the player; its file is never replaced.
    var currentEpisodeID: () -> UUID? = { AudioManager.shared.currentPlayable?.playableId }
    /// Downloads the server's copy to a temporary file and returns it. The URL carries the API key.
    var serverCopyDownloader: (URL) async throws -> URL = { try await PinePodsAdSkipCoordinator.downloadToTemporaryFile($0) }
    /// Puts a completely downloaded file in place of the episode's file and returns the new
    /// stored path. The old file stays until the new one is in place.
    var installServerCopy: (URL, Episode) throws -> String = { try PinePodsAdSkipCoordinator.installFile($0, for: $1) }
    /// Same network policy as the download manager's prefetch (Wi-Fi, or cellular when allowed).
    var upgradeNetworkAllowed: () -> Bool = { PodcastDownloadManager.shared.prefetchNetworkAllowed }
    /// Where completed replacement files wait when the swap cannot happen right away.
    var pendingDirectory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AdSkipPending", isDirectory: true)
    /// Pending files older than this are deleted at activation.
    static let pendingMaxAge: TimeInterval = 2 * 24 * 60 * 60
    /// Tells the Watch the phone got a new file for the episode (so what it holds is unknown).
    var watchCopyForgotten: (UUID) -> Void = { WatchAdRangesSync.forgetWatchCopy(episodeID: $0) }
    /// Tells the Watch side the phone file was replaced.
    var watchFileReplaced: (Episode) -> Void = { WatchAdRangesSync.episodeFileReplaced($0) }

    /// Every place ranges can change goes through here: the player, the Watch and the badges
    /// all re-read.
    private func rangesChanged() {
        playbackRangesChanged()
        watchRangesChanged()
        revision += 1
    }

    private enum Prepared: Equatable {
        case publisher
        case server
        case waiting(since: Date)
    }

    private var prepared: [UUID: Prepared] = [:]
    private var preparationTasks: [UUID: Task<Void, Never>] = [:]
    private var lastWaitingCheck: [UUID: Date] = [:]
    private var lastMarksCheck: [UUID: Date] = [:]
    private var marksInFlight = Set<NSManagedObjectID>()
    private var unreachableUntil: Date?
    private var lastAIStatusAt: Date?
    private var loopTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    private var playableCancellable: AnyCancellable?
    private var pendingFileChanges = Set<NSManagedObjectID>()
    private var fileChangeTask: Task<Void, Never>?
    private var badgeCache: [UUID: AdSkipBadgeState] = [:]

    // Coverage cache (the first N episodes of every chosen playlist) and the upgrade of
    // already-downloaded covered episodes.
    private var coveredOrder: [UUID] = []
    private var coveredIDs = Set<UUID>()
    private var coverageRefreshedAt: Date?
    private var coverageLoadScheduled = false
    private var upgradeTasks: [UUID: Task<Void, Never>] = [:]
    /// Covered episodes still waiting for something (the server's download, a free slot, the
    /// player, the Watch); keeps the loop running.
    private(set) var pendingUpgradeIDs = Set<UUID>()
    private var lastUpgradeCheck: [UUID: Date] = [:]
    private var upgradeFailedAt: [UUID: Date] = [:]
    private var upgradePassRunning = false

    init(
        context: NSManagedObjectContext, accounts: PinePodsAccountStore, connection: PinePodsConnectionService,
        defaults: UserDefaults = .standard
    ) {
        self.context = context
        self.accounts = accounts
        self.connection = connection
        self.defaults = defaults
        self.repository = PinePodsLinkRepository(context: context)
        self.playlistEpisodesProvider = { [weak self] identifier in
            PinePodsPlaylistLookup.episodes(
                for: identifier, limit: self?.episodesPerPlaylist ?? Self.defaultPlaylistLimit, in: context)
        }
        self.playlistChoicesProvider = { PinePodsPlaylistLookup.choices(in: context) }
        migrateIfNeeded()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: - Lifecycle

    /// Called when the bridge activates (an account exists).
    func activate() {
        AudioManager.shared.adSkipRangesProvider = { [weak self] episode, duration in
            self?.usableRanges(for: episode, assetDuration: duration) ?? []
        }
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: .NSManagedObjectContextObjectsDidChange, object: context, queue: nil
            ) { [weak self] notification in
                guard let self, Thread.isMainThread else { return }
                MainActor.assumeIsolated { self.contextDidChange(notification) }
            }
        }
        if playableCancellable == nil {
            playableCancellable = AudioManager.shared.$currentPlayable
                .removeDuplicates { $0?.playableId == $1?.playableId }
                .sink { [weak self] playable in
                    guard let self else { return }
                    if let episode = playable as? Episode { self.episodeDidLoad(episode) }
                    // The episode that blocked a file replacement may no longer be the loaded one.
                    if !self.pendingUpgradeIDs.isEmpty { Task { await self.runUpgradePass(force: true) } }
                }
        }
        removeOldPendingFiles()
        ensureLoop()
        Task { await self.runUpgradePass(force: true) }
    }

    /// Sign-out: stop skipping and release anything waiting. (Link rows are deleted by the bridge.)
    func deactivate() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        playableCancellable = nil
        loopTask?.cancel()
        loopTask = nil
        releaseAllWaiting()
        for task in upgradeTasks.values { task.cancel() }
        upgradeTasks.removeAll()
        pendingUpgradeIDs.removeAll()
        lastUpgradeCheck.removeAll()
        upgradeFailedAt.removeAll()
        prepared.removeAll()
        lastMarksCheck.removeAll()
        removePendingFiles { _ in true }
        rangesChanged()
    }

    // MARK: - Switches

    /// A show can offer "Skip Ads" when the account is connected, the show is matched and the
    /// server's AI add-on is ready.
    func isAvailable(for podcast: Podcast) -> Bool {
        guard let account = accounts.account, accounts.adRemovalReady,
              let link = podcast.pinepodsLink, link.connectionID == account.connectionID else { return false }
        return true
    }

    func isEnabled(for podcast: Podcast) -> Bool {
        guard let account = accounts.account, let link = podcast.pinepodsLink,
              link.connectionID == account.connectionID else { return false }
        return link.skipAdsEnabled && isSkipAdsOn
    }

    func setSkipAds(_ enabled: Bool, for podcast: Podcast) {
        guard let link = podcast.pinepodsLink else { return }
        // Choosing a show while the master switch is off turns it on.
        if enabled, !isSkipAdsOn { setSkipAdsOn(true) }
        guard link.skipAdsEnabled != enabled else { return }
        link.skipAdsEnabled = enabled
        if context.hasChanges { try? context.save() }
        if !enabled { releaseWaiting(in: podcast) }
        rangesChanged()
        if enabled { Task { await self.runUpgradePass(force: true) } }
    }

    // MARK: Master switch, chosen playlists, limit

    /// The master "Skip Ads" switch. Off: no server-copy downloads, no detection requests, no
    /// upgrades, no skipping, no badges, no ranges for the Watch. Nothing is deleted.
    var isSkipAdsOn: Bool { defaults.bool(forKey: Self.masterSwitchKey) }

    func setSkipAdsOn(_ enabled: Bool) {
        guard enabled != isSkipAdsOn else { return }
        defaults.set(enabled, forKey: Self.masterSwitchKey)
        if enabled {
            refreshCoverage()
            Task {
                await self.runUpgradePass(force: true)
                await self.recheckPendingMarks()
            }
        } else {
            stopWhatIsNoLongerWanted()
        }
        rangesChanged()
    }

    /// Chosen playlist identifiers, in the order they were chosen.
    var chosenPlaylistIDs: [String] {
        (defaults.array(forKey: Self.chosenPlaylistsKey) as? [String]) ?? []
    }

    private func storeChosenPlaylists(_ ids: [String]) {
        if ids.isEmpty { defaults.removeObject(forKey: Self.chosenPlaylistsKey) } else {
            defaults.set(ids, forKey: Self.chosenPlaylistsKey)
        }
    }

    func isPlaylistChosen(_ identifier: String) -> Bool { chosenPlaylistIDs.contains(identifier) }

    /// A playlist can offer "Skip Ads" when the account is connected and the server's AI add-on is
    /// ready.
    var canChoosePlaylists: Bool {
        accounts.account != nil && !accounts.needsAttention && accounts.adRemovalReady
    }

    /// Whether the playlist is covered and the master switch is on.
    func isSkippingAds(in playlist: Playlist) -> Bool {
        guard isSkipAdsOn, let id = PinePodsPlaylistLookup.identifier(for: playlist) else { return false }
        return isPlaylistChosen(id)
    }

    func setSkipAds(_ enabled: Bool, in playlist: Playlist) {
        guard let id = PinePodsPlaylistLookup.identifier(for: playlist) else { return }
        setPlaylist(id, chosen: enabled)
    }

    /// Adds or removes a playlist. Choosing one while the master switch is off turns it on.
    func setPlaylist(_ identifier: String, chosen: Bool) {
        var ids = chosenPlaylistIDs
        if chosen, !isSkipAdsOn { setSkipAdsOn(true) }
        let present = ids.contains(identifier)
        guard present != chosen else { rangesChanged(); return }
        if chosen { ids.append(identifier) } else { ids.removeAll { $0 == identifier } }
        storeChosenPlaylists(ids)
        coverageChanged(grew: chosen)
    }

    /// "Check up to N episodes per playlist" (5, 15, 30 or 50; 15 by default).
    var episodesPerPlaylist: Int {
        let stored = defaults.integer(forKey: Self.playlistLimitKey)
        return Self.playlistLimitChoices.contains(stored) ? stored : Self.defaultPlaylistLimit
    }

    func setEpisodesPerPlaylist(_ limit: Int) {
        guard Self.playlistLimitChoices.contains(limit), limit != episodesPerPlaylist else { return }
        defaults.set(limit, forKey: Self.playlistLimitKey)
        coverageChanged(grew: true)
    }

    /// The coverage definition changed: re-read it, stop what no longer applies, look for more.
    private func coverageChanged(grew: Bool) {
        guard isSkipAdsOn else { rangesChanged(); return }
        refreshCoverage()
        if !grew { stopWhatIsNoLongerWanted() }
        rangesChanged()
        if grew { Task { await self.runUpgradePass(force: true) } }
    }

    /// Episodes that were only eligible through what was just switched off stop here, like a
    /// show switch.
    private func stopWhatIsNoLongerWanted() {
        releaseIneligibleWaiting()
        for (id, task) in upgradeTasks where !isStillWanted(id) { task.cancel() }
        sweepPendingFiles()
        pendingUpgradeIDs = pendingUpgradeIDs.filter { isStillWanted($0) }
    }

    /// Chosen playlists with their names; identifiers of playlists that no longer exist are dropped.
    func chosenPlaylists() -> [PinePodsPlaylistChoice] {
        refreshCoverage()
        let titles = Dictionary(playlistChoicesProvider().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return chosenPlaylistIDs.compactMap { id in
            titles[id] ?? PinePodsPlaylistLookup.systemKey(from: id).map {
                PinePodsPlaylistChoice(id: id, title: $0.title, isBuiltIn: true)
            }
        }
    }

    /// True once, the first time the switch is on with nothing chosen: Settings asks "Start with
    /// On Deck?". Asking marks it as asked.
    func takeOnDeckStartOffer() -> Bool {
        guard isSkipAdsOn, chosenPlaylistIDs.isEmpty, !showRows().contains(where: \.enabled),
              !defaults.bool(forKey: Self.startPromptKey) else { return false }
        defaults.set(true, forKey: Self.startPromptKey)
        return true
    }

    /// One time, when this version first runs: an account that is already connected keeps its
    /// behaviour (master on, On Deck chosen unless its old switch was explicitly off). Anyone
    /// connecting later starts with the master switch off and nothing chosen.
    func migrateIfNeeded() {
        guard !defaults.bool(forKey: Self.migrationKey) else { return }
        defaults.set(true, forKey: Self.migrationKey)
        let legacy = defaults.object(forKey: Self.legacyOnDeckKey) as? Bool
        defaults.removeObject(forKey: Self.legacyOnDeckKey)
        guard accounts.isConnected else { return }
        defaults.set(true, forKey: Self.masterSwitchKey)
        if legacy != false { storeChosenPlaylists([Self.onDeckIdentifier]) }
    }

    private func isStillWanted(_ id: UUID) -> Bool {
        guard let episode = fetchEpisode(id) else { return false }
        return anySwitchOn(for: episode)
    }

    struct ShowRow: Equatable, Identifiable {
        let id: NSManagedObjectID
        let title: String
        let enabled: Bool
    }

    /// Matched shows of the connected account, by title.
    func showRows() -> [ShowRow] {
        guard let account = accounts.account else { return [] }
        return repository.podcastLinks(connectionID: account.connectionID)
            .compactMap { link -> ShowRow? in
                guard let podcast = link.podcast else { return nil }
                return ShowRow(id: podcast.objectID, title: podcast.title ?? "Untitled", enabled: link.skipAdsEnabled)
            }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    func setSkipAds(_ enabled: Bool, podcastID: NSManagedObjectID) {
        guard let podcast = try? context.existingObject(with: podcastID) as? Podcast else { return }
        setSkipAds(enabled, for: podcast)
    }

    // MARK: - AI status

    /// Refreshes the cached "AI add-on is ready" flag. Failures keep the last known value.
    func refreshAIStatus(force: Bool = false) async {
        guard accounts.isConnected, !accounts.needsAttention,
              let client = try? connection.makeClient() else { return }
        let current = now()
        if !force, let last = lastAIStatusAt, current.timeIntervalSince(last) < Self.aiStatusInterval { return }
        lastAIStatusAt = current
        guard let status = try? await withTimeout(Self.availabilityTimeout, { try await client.aiStatus() }) else { return }
        if accounts.adRemovalReady != status.adRemovalReady {
            accounts.adRemovalReady = status.adRemovalReady
            revision += 1
        }
    }

    // MARK: - Choosing a download source

    /// Called synchronously by the download manager when it is about to start an episode.
    /// `.waiting` defers the download; `resumeDownload` is called when it can go ahead.
    func downloadSource(for episode: Episode, download: Download) -> PinePodsAdSkipSource {
        guard let id = episode.id, activeSkipLink(for: episode) != nil else { return .publisher }
        // A retry after a failure (a missing server copy included) always uses the publisher.
        if download.retryCount != 0 {
            prepared[id] = nil
            return .publisher
        }
        if let state = prepared[id] {
            switch state {
            case .publisher:
                prepared[id] = nil
                return .publisher
            case .server:
                prepared[id] = nil
                guard let url = streamURL(for: episode) else { return .publisher }
                return .server(url)
            case .waiting:
                return .waiting
            }
        }
        if !isNetworkAvailable() || (unreachableUntil ?? .distantPast) > now() { return .publisher }
        guard preparationTasks[id] == nil else { return .waiting }
        let manual = download.downloadSource == "manual"
        let objectID = episode.objectID
        preparationTasks[id] = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.resolve(episodeObjectID: objectID, manual: manual, mayRequestDetection: true)
            self.preparationTasks[id] = nil
            self.finishPreparing(id, outcome)
        }
        return .waiting
    }

    /// Waits for a preparation started by `downloadSource` (tests).
    func awaitPreparation(of id: UUID) async {
        await preparationTasks[id]?.value
    }

    private func finishPreparing(_ id: UUID, _ outcome: Prepared) {
        prepared[id] = outcome
        switch outcome {
        case .waiting:
            lastWaitingCheck[id] = now()
            ensureLoop()
        case .publisher, .server:
            resumeDownload(id)
        }
    }

    /// The availability check and, when needed, the request for the server to fetch the episode.
    /// Any failure is `.publisher`.
    private func resolve(episodeObjectID: NSManagedObjectID, manual: Bool, mayRequestDetection: Bool) async -> Prepared {
        guard let episode = try? context.existingObject(with: episodeObjectID) as? Episode,
              !episode.isDeleted, activeSkipLink(for: episode) != nil,
              let account = accounts.account,
              let client = try? connection.makeClient() else { return .publisher }

        let link = repository.episodeLink(for: episode, connectionID: account.connectionID)
        let knownID = link.remoteEpisodeID
        let audioURL = episode.enclosureURL

        let check: AvailabilityCheck
        do {
            check = try await availability(client: client, knownID: knownID, audioURL: audioURL)
        } catch {
            noteFailure(error)
            return .publisher
        }
        guard !episode.isDeleted, !link.isDeleted else { return .publisher }
        guard case let .checked(remoteID, isDownloaded) = check else {
            // The server does not list the episode (yet): Audara often sees a new episode before
            // the server has refreshed the feed. An automatic download waits for it, counted from
            // when it was queued so a relaunch does not restart the clock.
            return manual ? .publisher : .waiting(since: episode.download?.queuedAt ?? now())
        }
        if link.remoteEpisodeID != remoteID {
            link.remoteEpisodeID = remoteID
            link.hasSyncedBaseline = false
        }
        if isDownloaded {
            if context.hasChanges { try? context.save() }
            return .server
        }

        let current = now()
        let requestedAt = link.adDetectionRequestedAt
        let requestIsLive = requestedAt.map { current.timeIntervalSince($0) < Self.waitingGiveUp } ?? false
        if !requestIsLive {
            guard mayRequestDetection else {
                if context.hasChanges { try? context.save() }
                return .publisher
            }
            if manual {
                // The listener wants the episode now: ask the server to fetch it (so it can be
                // analysed) without making the download wait for the answer.
                link.adDetectionRequestedAt = current
                if context.hasChanges { try? context.save() }
                Task.detached { try? await client.detectAds(episodeID: remoteID, downloadFirst: true) }
                return .publisher
            }
            do {
                try await withTimeout(Self.availabilityTimeout) {
                    try await client.detectAds(episodeID: remoteID, downloadFirst: true)
                }
            } catch {
                noteFailure(error)
                return .publisher
            }
            guard !episode.isDeleted, !link.isDeleted else { return .publisher }
            link.adDetectionRequestedAt = current
            if context.hasChanges { try? context.save() }
            return .waiting(since: current)
        }
        if context.hasChanges { try? context.save() }
        if manual { return .publisher }
        return .waiting(since: requestedAt ?? current)
    }

    private func availability(client: PinePodsAPIClient, knownID: Int64, audioURL: String?) async throws -> AvailabilityCheck {
        try await withTimeout(Self.availabilityTimeout) { () async throws -> AvailabilityCheck in
            var remoteID = knownID
            if remoteID == 0 {
                guard let audioURL, let found = try await client.episodeID(forAudioURL: audioURL) else { return .notOnServer }
                remoteID = found
            }
            let record = try await client.episodeMetadata(episodeID: remoteID)
            return .checked(remoteID: remoteID, isDownloaded: record.isDownloaded ?? false)
        }
    }

    private enum AvailabilityCheck: Sendable {
        case notOnServer
        case checked(remoteID: Int64, isDownloaded: Bool)
    }

    /// A server that cannot be reached is skipped by new downloads for a minute.
    private func noteFailure(_ error: Error) {
        if let api = error as? PinePodsAPIError, api.isAuthentication || api == .notFound { return }
        unreachableUntil = now().addingTimeInterval(Self.unreachableBackoff)
        logger.info("PinePods server not reachable for ad skipping: \(PinePodsRedactor.redact(String(describing: error)), privacy: .public)")
    }

    private func streamURL(for episode: Episode) -> URL? {
        guard let remoteID = episode.pinepodsLink?.remoteEpisodeID, remoteID != 0,
              let client = try? connection.makeClient() else { return nil }
        return client.streamURL(episodeID: remoteID)
    }

    /// True for a request to the server's stream endpoint (looks at the path only).
    nonisolated static func isServerStreamURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.path.contains("/api/data/stream/") && (url.query?.contains("api_key=") ?? false)
    }

    /// The playlist route needs the chosen playlists AND the server's AI add-on: without it nothing
    /// can be detected, so nothing waits, no detection is requested and no badge shows.
    private var playlistRouteOn: Bool { accounts.adRemovalReady && !chosenPlaylistIDs.isEmpty }

    /// The episode's show link when it is matched to the connected account.
    private func matchedShowLink(for episode: Episode) -> PinePodsPodcastLink? {
        guard let account = accounts.account, !accounts.needsAttention,
              let link = episode.podcast?.pinepodsLink,
              link.connectionID == account.connectionID else { return nil }
        return link
    }

    /// The show link when the episode is eligible for ad skipping (to acquire the server's copy):
    /// the master switch is on, its show is matched to the connected account AND (the show's switch
    /// is on OR the episode is within the first N of a chosen playlist now).
    private func activeSkipLink(for episode: Episode) -> PinePodsPodcastLink? {
        guard isSkipAdsOn, let link = matchedShowLink(for: episode) else { return nil }
        if link.skipAdsEnabled { return link }
        guard playlistRouteOn, let id = episode.id, isCovered(id, refreshing: true) else { return nil }
        return link
    }

    /// Whether a switch applies to the episode's show (playlist membership not needed): the rule
    /// for keeping already-found marks in use, so leaving a playlist mid-listen changes nothing.
    private func anySwitchOn(for episode: Episode) -> Bool {
        guard isSkipAdsOn, let show = matchedShowLink(for: episode) else { return false }
        return show.skipAdsEnabled || playlistRouteOn
    }

    // MARK: - Playlist coverage cache

    private func isCovered(_ id: UUID, refreshing: Bool) -> Bool {
        if refreshing {
            if coverageRefreshedAt.map({ now().timeIntervalSince($0) >= Self.coverageCacheMaxAge }) ?? true {
                refreshCoverage()
            }
        } else if coverageRefreshedAt == nil, !coverageLoadScheduled {
            // Badges are read while views draw: never publish from here. Load on the next turn
            // (the change bumps `revision`, which redraws the badges).
            coverageLoadScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.coverageLoadScheduled = false
                if self.coverageRefreshedAt == nil { self.refreshCoverage() }
            }
        }
        return coveredIDs.contains(id)
    }

    /// Re-reads the first N episodes of every chosen playlist (once per pass, never per row) and
    /// drops the identifiers of playlists that no longer exist.
    func refreshCoverage() {
        let chosen = chosenPlaylistIDs
        let limit = episodesPerPlaylist
        var kept: [String] = []
        var order: [UUID] = []
        var seen = Set<UUID>()
        for identifier in chosen {
            guard let episodes = playlistEpisodesProvider(identifier) else {
                // Gone. Built-in lists are never dropped (they may not be seeded yet).
                if PinePodsPlaylistLookup.isBuiltIn(identifier), PinePodsPlaylistLookup.systemKey(from: identifier) != nil {
                    kept.append(identifier)
                }
                continue
            }
            kept.append(identifier)
            for id in episodes.prefix(limit).compactMap(\.id) where seen.insert(id).inserted { order.append(id) }
        }
        if kept != chosen {
            storeChosenPlaylists(kept)
            revision += 1
        }
        applyCoverage(order)
    }

    /// The home screen refreshed: re-read the coverage so badges and the upgrade pass follow it.
    func homeDidRefresh() {
        guard accounts.isConnected, isSkipAdsOn, !chosenPlaylistIDs.isEmpty else { return }
        refreshCoverage()
    }

    private func applyCoverage(_ order: [UUID]) {
        let grew = !Set(order).isSubset(of: coveredIDs)
        let changed = order != coveredOrder
        coveredOrder = order
        coveredIDs = Set(order)
        coverageRefreshedAt = now()
        guard changed else { return }
        revision += 1
        if grew, accounts.isConnected, isSkipAdsOn { Task { await self.runUpgradePass() } }
    }

    // MARK: - Waiting downloads

    private var waitingIDs: [UUID] {
        prepared.compactMap { id, state in
            if case .waiting = state { return id }
            return nil
        }
    }

    private func releaseAllWaiting() {
        for id in waitingIDs {
            prepared[id] = .publisher
            resumeDownload(id)
        }
    }

    /// Releases waiting downloads that are no longer eligible (a switch was turned off).
    private func releaseIneligibleWaiting() {
        for id in waitingIDs {
            guard let episode = fetchEpisode(id), activeSkipLink(for: episode) != nil else {
                prepared[id] = .publisher
                resumeDownload(id)
                continue
            }
        }
    }

    private func releaseWaiting(in podcast: Podcast) {
        for id in waitingIDs {
            guard let episode = fetchEpisode(id), episode.podcast == podcast else { continue }
            prepared[id] = .publisher
            resumeDownload(id)
        }
    }

    /// Re-checks episodes waiting for the server's copy; gives up after 20 minutes.
    func recheckWaiting() async {
        let current = now()
        for id in waitingIDs {
            guard case .waiting(let since) = prepared[id] else { continue }
            guard let episode = fetchEpisode(id), episode.localFileURL == nil,
                  episode.download?.status == "queued", activeSkipLink(for: episode) != nil else {
                prepared[id] = .publisher
                resumeDownload(id)
                continue
            }
            // Out of time: one last look (the app may have been suspended while the server
            // fetched the file), then the publisher's copy.
            let expired = current.timeIntervalSince(since) >= Self.waitingGiveUp
            if !expired, let last = lastWaitingCheck[id], current.timeIntervalSince(last) < Self.waitingRecheckInterval { continue }
            lastWaitingCheck[id] = current
            let outcome = await resolve(episodeObjectID: episode.objectID, manual: false, mayRequestDetection: !expired)
            guard case .waiting = prepared[id] else { continue }
            if case .waiting = outcome {
                if expired { finishPreparing(id, .publisher) }
                continue
            }
            finishPreparing(id, outcome)
        }
    }

    // MARK: - After a download

    /// A podcast download finished. `fromServer`: the file is the server's copy.
    func downloadFinished(episode: Episode, fromServer: Bool) {
        if let id = episode.id {
            prepared[id] = nil
            lastWaitingCheck[id] = nil
        }
        if let id = episode.id { watchCopyForgotten(id) }
        guard let account = accounts.account else { return }
        let showIsLinked = episode.podcast?.pinepodsLink?.connectionID == account.connectionID
        guard let link = episode.pinepodsLink ?? (fromServer && showIsLinked
            ? repository.episodeLink(for: episode, connectionID: account.connectionID) : nil) else { return }
        // A new file: whatever was known about the old one no longer applies.
        Self.clearMarks(link)
        link.adDetectionRequestedAt = nil
        link.localFileIsServerCopy = fromServer && showIsLinked
        if context.hasChanges { try? context.save() }
        rangesChanged()
        if link.localFileIsServerCopy {
            let objectID = episode.objectID
            Task { await self.refreshMarks(episodeObjectID: objectID) }
            ensureLoop()
        }
    }

    /// Forgets the marks and the "server copy" flag (the file is gone or was replaced).
    static func clearMarks(_ link: PinePodsEpisodeLink) {
        link.adSegmentsJSON = nil
        link.adAnalyzedDuration = 0
        link.adAudioDownloadState = nil
        link.adMarksFetchedAt = nil
        link.localFileIsServerCopy = false
    }

    private func contextDidChange(_ notification: Notification) {
        guard accounts.isConnected,
              let updated = notification.userInfo?[NSUpdatedObjectsKey] as? Set<NSManagedObject> else { return }
        for object in updated {
            guard let episode = object as? Episode,
                  episode.changedValuesForCurrentEvent().keys.contains("localFileURL"),
                  episode.localFileURL == nil, let link = episode.pinepodsLink,
                  link.localFileIsServerCopy || link.adSegmentsJSON != nil || link.adAudioDownloadState != nil else { continue }
            pendingFileChanges.insert(episode.objectID)
        }
        guard !pendingFileChanges.isEmpty, fileChangeTask == nil else { return }
        // Changing rows inside the change notification would re-enter the context; do it next turn.
        fileChangeTask = Task { [weak self] in
            await Task.yield()
            self?.clearMarksForRemovedFiles()
        }
    }

    func clearMarksForRemovedFiles() {
        fileChangeTask = nil
        let ids = pendingFileChanges
        pendingFileChanges.removeAll()
        var changed = false
        for id in ids {
            guard let episode = try? context.existingObject(with: id) as? Episode, !episode.isDeleted,
                  episode.localFileURL == nil else { continue }
            if let episodeID = episode.id { watchCopyForgotten(episodeID) }
            guard let link = episode.pinepodsLink else { continue }
            Self.clearMarks(link)
            changed = true
        }
        if context.hasChanges { try? context.save() }
        if changed { rangesChanged() }
    }

    // MARK: - Marks

    /// Normalised marks stored with an episode link.
    struct StoredMarks: Equatable {
        var ranges: [AdRange]
        var analyzedDuration: Double
        var downloadState: String?
    }

    /// What to store for the server's answer, or nil when the server has not analysed the
    /// episode yet (no analysis and no marks).
    nonisolated static func storedMarks(from response: PinePodsSkipSegments) -> StoredMarks? {
        guard response.adAudio?.analyzed != nil || !response.segments.isEmpty else { return nil }
        return StoredMarks(
            ranges: AdSegmentNormalizer.ranges(from: response.segments),
            analyzedDuration: response.adAudio?.analyzed?.duration ?? 0,
            downloadState: response.adAudio?.download
        )
    }

    /// Fetches the marks for an episode and stores them. When the server has none yet, asks it
    /// to analyse the episode (once) and leaves the episode pending.
    func refreshMarks(episodeObjectID: NSManagedObjectID) async {
        guard marksInFlight.insert(episodeObjectID).inserted else { return }
        defer { marksInFlight.remove(episodeObjectID) }
        guard isSkipAdsOn, accounts.account != nil, !accounts.needsAttention,
              let episode = try? context.existingObject(with: episodeObjectID) as? Episode,
              let link = episode.pinepodsLink, link.remoteEpisodeID != 0,
              let client = try? connection.makeClient() else { return }
        let remoteID = link.remoteEpisodeID
        if let id = episode.id { lastMarksCheck[id] = now() }

        let response: PinePodsSkipSegments
        do {
            response = try await withTimeout(Self.marksTimeout) { try await client.episodeSkipSegments(episodeID: remoteID) }
        } catch {
            return
        }
        guard !episode.isDeleted, !link.isDeleted, link.remoteEpisodeID == remoteID else { return }

        if let stored = Self.storedMarks(from: response) {
            link.adSegmentsJSON = (try? JSONEncoder().encode(stored.ranges)).flatMap { String(data: $0, encoding: .utf8) }
            link.adAnalyzedDuration = stored.analyzedDuration
            link.adAudioDownloadState = stored.downloadState
            link.adMarksFetchedAt = now()
        } else if link.localFileIsServerCopy, link.adDetectionRequestedAt == nil {
            // Nothing analysed yet: ask once (the file is already on the server).
            if (try? await withTimeout(Self.availabilityTimeout, { try await client.detectAds(episodeID: remoteID, downloadFirst: false) })) != nil,
               !link.isDeleted {
                link.adDetectionRequestedAt = now()
            }
        }
        if context.hasChanges { try? context.save() }
        rangesChanged()
    }

    /// Server-copy episodes still without marks, newer than 24 hours.
    private func episodesAwaitingMarks() -> [Episode] {
        guard isSkipAdsOn, let account = accounts.account else { return [] }
        let request = PinePodsEpisodeLink.fetchRequest()
        request.predicate = NSPredicate(
            format: "connectionID == %@ AND localFileIsServerCopy == YES AND adSegmentsJSON == nil", account.connectionID)
        let current = now()
        return ((try? context.fetch(request)) ?? []).compactMap { link in
            guard let episode = link.episode, episode.localFileURL != nil else { return nil }
            let since = episode.download?.completedAt ?? link.adDetectionRequestedAt
            guard let since, current.timeIntervalSince(since) < Self.marksGiveUp else { return nil }
            return episode
        }
    }

    func recheckPendingMarks() async {
        let current = now()
        for episode in episodesAwaitingMarks() {
            if let id = episode.id, let last = lastMarksCheck[id], current.timeIntervalSince(last) < Self.marksRecheckInterval { continue }
            await refreshMarks(episodeObjectID: episode.objectID)
        }
    }

    /// A server-copy episode was loaded in the player: marks may have arrived or been corrected.
    private func episodeDidLoad(_ episode: Episode) {
        guard isSkipAdsOn, accounts.account != nil, let link = episode.pinepodsLink, link.localFileIsServerCopy else { return }
        let objectID = episode.objectID
        Task { await self.refreshMarks(episodeObjectID: objectID) }
    }

    // MARK: - Playback ranges

    /// Ranges the player may skip for this episode, or none when the marks do not fit the file.
    func usableRanges(for episode: Episode, assetDuration: Double?) -> [AdRange] {
        guard let account = accounts.account,
              let show = episode.podcast?.pinepodsLink, show.connectionID == account.connectionID,
              isSkipAdsOn, show.skipAdsEnabled || playlistRouteOn,
              let link = episode.pinepodsLink, let json = link.adSegmentsJSON,
              let ranges = try? JSONDecoder().decode([AdRange].self, from: Data(json.utf8)), !ranges.isEmpty else { return [] }
        let isServerCopy = link.localFileIsServerCopy && episode.localFileURL != nil
        guard AdMarksFitRule.isUsable(
            localFileIsServerCopy: isServerCopy,
            downloadState: link.adAudioDownloadState,
            analyzedDuration: link.adAnalyzedDuration,
            assetDuration: assetDuration
        ) else { return [] }
        return ranges
    }

    // MARK: - Badges

    /// What the ad-skip badge on an episode's artwork shows. A pure function of the episode's
    /// link fields, the switches, the cached playlist coverage and the upgrade/waiting state.
    func badgeState(for episode: Episode) -> AdSkipBadgeState {
        guard isSkipAdsOn, let show = matchedShowLink(for: episode),
              show.skipAdsEnabled || playlistRouteOn else { return .none }
        let id = episode.id
        let eligible = show.skipAdsEnabled || (playlistRouteOn && id.map { isCovered($0, refreshing: false) } == true)

        if episode.localFileURL == nil {
            // Not downloaded: waiting for the server's copy is the only thing worth showing.
            if eligible, let id, case .waiting? = prepared[id] { return .checking }
            return .none
        }
        guard let link = episode.pinepodsLink, link.localFileIsServerCopy else {
            // The publisher's copy: only an upgrade in progress shows anything.
            if eligible, let id, upgradeTasks[id] != nil || pendingUpgradeIDs.contains(id) { return .checking }
            return .none
        }
        guard let json = link.adSegmentsJSON,
              let ranges = try? JSONDecoder().decode([AdRange].self, from: Data(json.utf8)) else {
            return eligible ? .checking : .none
        }
        if ranges.isEmpty { return .noAds }
        return usableRanges(for: episode, assetDuration: nil).isEmpty ? .none : .ready
    }

    /// Same, by episode id (rows hold ids, not managed objects). Cached until `revision` changes.
    func badgeState(forEpisodeID id: UUID) -> AdSkipBadgeState {
        guard accounts.account != nil else { return .none }
        if let cached = badgeCache[id] { return cached }
        let state = fetchEpisode(id).map { badgeState(for: $0) } ?? .none
        badgeCache[id] = state
        return state
    }

    // MARK: - Status

    /// Counts across the covered episodes (the first N of every chosen playlist, plus episodes of
    /// switched-on shows that have a server copy or a pending check). "Couldn't be checked":
    /// detection was requested and the coordinator has given up on it under its usual limits.
    /// Meant for Settings; reads the database, so never call it while a view draws.
    func coverageStatus() -> PinePodsCoverageStatus {
        guard isSkipAdsOn, let account = accounts.account, !accounts.needsAttention else { return PinePodsCoverageStatus() }
        refreshCoverage()
        var episodes = fetchEpisodes(ids: coveredOrder)
        let request = PinePodsEpisodeLink.fetchRequest()
        request.predicate = NSPredicate(
            format: "connectionID == %@ AND (localFileIsServerCopy == YES OR adDetectionRequestedAt != nil)", account.connectionID)
        for link in (try? context.fetch(request)) ?? [] {
            if let episode = link.episode, episode.podcast?.pinepodsLink?.skipAdsEnabled == true { episodes.append(episode) }
        }
        var seen = Set<NSManagedObjectID>()
        var status = PinePodsCoverageStatus()
        for episode in episodes where !episode.isDeleted && seen.insert(episode.objectID).inserted {
            guard matchedShowLink(for: episode) != nil else { continue }
            switch coverageOutcome(of: episode) {
            case .ready?: status.ready += 1
            case .checking?: status.checking += 1
            case .failed?: status.failed += 1
            case nil: break
            }
        }
        return status
    }

    private enum CoverageOutcome { case ready, checking, failed }

    private func coverageOutcome(of episode: Episode) -> CoverageOutcome? {
        let link = episode.pinepodsLink
        let current = now()
        switch badgeState(for: episode) {
        case .ready, .noAds:
            return .ready
        case .checking:
            if let link, link.localFileIsServerCopy, episode.localFileURL != nil, link.adSegmentsJSON == nil,
               let since = episode.download?.completedAt ?? link.adDetectionRequestedAt,
               current.timeIntervalSince(since) >= Self.marksGiveUp {
                return .failed
            }
            return .checking
        case .none:
            guard let link, !link.localFileIsServerCopy, let requestedAt = link.adDetectionRequestedAt,
                  current.timeIntervalSince(requestedAt) >= Self.waitingGiveUp else { return nil }
            return .failed
        }
    }

    private func fetchEpisodes(ids: [UUID]) -> [Episode] {
        guard !ids.isEmpty else { return [] }
        let request = Episode.fetchRequest()
        request.predicate = NSPredicate(format: "id IN %@", ids as NSArray)
        let found = (try? context.fetch(request)) ?? []
        let byID = Dictionary(found.compactMap { episode in episode.id.map { ($0, episode) } }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    // MARK: - Upgrading downloaded covered episodes

    /// Looks at the first N episodes of every chosen playlist whose file is the publisher's copy and moves them to
    /// the server's copy: asks the server to fetch and analyse the episode, then downloads its
    /// copy and swaps it in once complete. `force` ignores the per-episode check interval.
    func runUpgradePass(force: Bool = false) async {
        guard !upgradePassRunning, isSkipAdsOn, accounts.isConnected, !accounts.needsAttention, accounts.adRemovalReady,
              isNetworkAvailable(), (unreachableUntil ?? .distantPast) <= now(),
              let client = try? connection.makeClient() else { return }
        upgradePassRunning = true
        defer { upgradePassRunning = false }
        refreshCoverage()
        let playingID = currentEpisodeID()
        let current = now()
        var pending = Set<UUID>()
        let candidates = coveredOrder.compactMap { fetchEpisode($0) }
        var unreached = candidates.compactMap(\.id)

        for episode in candidates {
            guard let id = episode.id else { continue }
            unreached.removeAll { $0 == id }
            guard !episode.isDeleted, episode.localFileURL != nil, activeSkipLink(for: episode) != nil else { continue }
            if episode.pinepodsLink?.localFileIsServerCopy == true { continue }
            if upgradeTasks[id] != nil { pending.insert(id); continue }
            if let status = episode.download?.status, status == "queued" || status == "downloading" { continue }
            if let failed = upgradeFailedAt[id], current.timeIntervalSince(failed) < Self.upgradeRetryInterval { continue }
            if !force, let last = lastUpgradeCheck[id], current.timeIntervalSince(last) < Self.upgradeCheckInterval {
                if pendingUpgradeIDs.contains(id) { pending.insert(id) }
                continue
            }
            lastUpgradeCheck[id] = current

            let known = episode.pinepodsLink?.remoteEpisodeID ?? 0
            let check: AvailabilityCheck
            do {
                check = try await availability(client: client, knownID: known, audioURL: episode.enclosureURL)
            } catch {
                noteFailure(error)
                pending.formUnion(unreached)
                pending.insert(id)
                break
            }
            guard !episode.isDeleted, let account = accounts.account,
                  case let .checked(remoteID, isDownloaded) = check else { continue }
            let link = repository.episodeLink(for: episode, connectionID: account.connectionID)
            if link.remoteEpisodeID != remoteID {
                link.remoteEpisodeID = remoteID
                link.hasSyncedBaseline = false
            }
            if isDownloaded {
                pending.insert(id)
                if canReplaceFile(of: episode, playingID: playingID), upgradeTasks.count < Self.upgradeConcurrency,
                   pendingFile(for: id, remoteID: remoteID) != nil || upgradeNetworkAllowed() {
                    startUpgrade(episode: episode, remoteID: remoteID)
                }
            } else if let requestedAt = link.adDetectionRequestedAt {
                // Asked before: wait while the request is live, never ask a second time.
                if current.timeIntervalSince(requestedAt) < Self.waitingGiveUp { pending.insert(id) }
            } else {
                do {
                    try await withTimeout(Self.availabilityTimeout) {
                        try await client.detectAds(episodeID: remoteID, downloadFirst: true)
                    }
                } catch {
                    noteFailure(error)
                    pending.formUnion(unreached)
                    break
                }
                guard !episode.isDeleted, !link.isDeleted else { continue }
                link.adDetectionRequestedAt = now()
                pending.insert(id)
            }
        }
        if context.hasChanges { try? context.save() }
        sweepPendingFiles()
        // Keep what is already known to be pending for episodes this pass did not look at.
        pendingUpgradeIDs = pending.union(pendingUpgradeIDs.filter { upgradeTasks[$0] != nil })
        revision += 1
        ensureLoop()
    }

    /// The episode's file may be swapped now: it is not the loaded episode, and the Watch is not
    /// in the middle of receiving the old file.
    private func canReplaceFile(of episode: Episode, playingID: UUID?) -> Bool {
        if let id = episode.id, id == playingID { return false }
        let watchState = (episode.watchSyncState?.state ?? "idle").lowercased()
        return !["transferring", "awaitingconfirmation"].contains(watchState)
    }

    private func startUpgrade(episode: Episode, remoteID: Int64) {
        guard let id = episode.id, upgradeTasks[id] == nil else { return }
        let objectID = episode.objectID
        upgradeTasks[id] = Task { [weak self] in
            guard let self else { return }
            let installed = await self.performUpgrade(episodeObjectID: objectID, remoteID: remoteID)
            self.upgradeTasks[id] = nil
            if installed { self.pendingUpgradeIDs.remove(id) }
            self.revision += 1
        }
        revision += 1
    }

    /// Replacement downloads running now.
    var upgradesInFlight: Int { upgradeTasks.count }

    /// True when the episode is eligible for ad skipping (see `activeSkipLink`).
    func isEligible(_ episode: Episode) -> Bool { activeSkipLink(for: episode) != nil }

    /// Waits for running replacement downloads (tests).
    func awaitUpgrades() async {
        for task in Array(upgradeTasks.values) { await task.value }
    }

    // MARK: Pending files

    /// A finished download whose swap could not happen yet is kept as
    /// `<episodeUUID>-<remoteID>.<ext>` in `pendingDirectory` (Caches, never tmp).
    private func pendingFiles() -> [(url: URL, episodeID: UUID, remoteID: Int64)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: pendingDirectory, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url in
            let name = url.deletingPathExtension().lastPathComponent
            guard name.count > 37, let id = UUID(uuidString: String(name.prefix(36))),
                  let remote = Int64(name.dropFirst(37)) else { return nil }
            return (url, id, remote)
        }
    }

    func pendingFile(for id: UUID, remoteID: Int64) -> URL? {
        pendingFiles().first { $0.episodeID == id && $0.remoteID == remoteID }?.url
    }

    private func keepPending(_ temporary: URL, id: UUID, remoteID: Int64) -> URL {
        let fm = FileManager.default
        let ext = temporary.pathExtension.isEmpty ? "download" : temporary.pathExtension
        let kept = pendingDirectory.appendingPathComponent("\(id.uuidString)-\(remoteID).\(ext)")
        do {
            try fm.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
            try? fm.removeItem(at: kept)
            try fm.moveItem(at: temporary, to: kept)
            return kept
        } catch {
            return temporary
        }
    }

    private func removePendingFiles(where shouldRemove: (UUID) -> Bool) {
        for file in pendingFiles() where shouldRemove(file.episodeID) { try? FileManager.default.removeItem(at: file.url) }
    }

    /// Deletes pending files whose episode is gone, no longer wanted, already the server's copy,
    /// or matched to another server episode.
    func sweepPendingFiles() {
        for file in pendingFiles() {
            let wanted: Bool = {
                guard let episode = fetchEpisode(file.episodeID), !episode.isDeleted, episode.localFileURL != nil,
                      anySwitchOn(for: episode), let link = episode.pinepodsLink else { return false }
                return !link.localFileIsServerCopy && (link.remoteEpisodeID == 0 || link.remoteEpisodeID == file.remoteID)
            }()
            if !wanted { try? FileManager.default.removeItem(at: file.url) }
        }
    }

    /// At activation: pending files older than two days go.
    func removeOldPendingFiles() {
        let limit = now().addingTimeInterval(-Self.pendingMaxAge)
        for file in pendingFiles() {
            let modified = (try? file.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < limit { try? FileManager.default.removeItem(at: file.url) }
        }
    }

    /// Downloads the server's copy (or takes the pending one) and swaps it in once complete; when
    /// the swap cannot happen right now the finished file waits in `pendingDirectory`.
    private func performUpgrade(episodeObjectID: NSManagedObjectID, remoteID: Int64) async -> Bool {
        guard let episode = try? context.existingObject(with: episodeObjectID) as? Episode, !episode.isDeleted,
              let id = episode.id, let url = streamURL(for: episode) else { return false }
        let source: URL
        if let pending = pendingFile(for: id, remoteID: remoteID) {
            source = pending
        } else {
            do {
                source = keepPending(try await serverCopyDownloader(url), id: id, remoteID: remoteID)
            } catch {
                logger.info("Server copy download failed: \(PinePodsRedactor.redact(String(describing: error)), privacy: .public)")
                upgradeFailedAt[id] = now()
                return false
            }
        }

        // The world may have moved while the file came down.
        guard !Task.isCancelled, !episode.isDeleted, anySwitchOn(for: episode),
              let link = episode.pinepodsLink, link.remoteEpisodeID == remoteID, !link.localFileIsServerCopy,
              episode.localFileURL != nil else {
            sweepPendingFiles()
            return false
        }
        guard canReplaceFile(of: episode, playingID: currentEpisodeID()) else {
            return false   // stays pending, file kept; the next pass installs it without downloading
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value ?? 0
        let stored: String
        do {
            stored = try installServerCopy(source, episode)
        } catch {
            logger.info("Could not put the server copy in place: \(PinePodsRedactor.redact(String(describing: error)), privacy: .public)")
            upgradeFailedAt[id] = now()
            return false
        }
        try? FileManager.default.removeItem(at: source)
        episode.localFileURL = stored
        if let download = episode.download {
            download.status = "completed"
            download.completedAt = now()
            download.progress = 1
            if size > 0 { download.bytesDownloaded = size; download.bytesTotal = size }
        }
        Self.clearMarks(link)
        link.adDetectionRequestedAt = episode.download == nil ? now() : nil
        link.localFileIsServerCopy = true
        if context.hasChanges { try? context.save() }
        upgradeFailedAt[id] = nil
        watchFileReplaced(episode)
        rangesChanged()
        await refreshMarks(episodeObjectID: episodeObjectID)
        return true
    }

    /// Default downloader: a plain foreground download into a temporary file of our own.
    nonisolated static func downloadToTemporaryFile(_ url: URL) async throws -> URL {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (location, response): (URL, URLResponse)
        do {
            (location, response) = try await session.download(from: url)
        } catch {
            throw UpgradeError.failed(PinePodsRedactor.redact(String(describing: error)))
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value
        if let reason = PodcastDownloadManager.downloadRejectionReason(response: response, downloadedBytes: size, expectedLength: 0) {
            try? FileManager.default.removeItem(at: location)
            throw UpgradeError.failed(reason)
        }
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("adskip-\(UUID().uuidString).download")
        try FileManager.default.moveItem(at: location, to: kept)
        return kept
    }

    enum UpgradeError: Error { case failed(String), noDestination }

    /// Default installer: moves the finished file next to the old one and swaps them in one step.
    static func installFile(_ temporary: URL, for episode: Episode) throws -> String {
        let storage = StorageService.shared
        guard let destination = storage.episodeFileURL(for: episode) else { throw UpgradeError.noDestination }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let oldStored = episode.localFileURL
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: destination)
        }
        try? storage.setExcludedFromBackup(for: destination)
        // A file kept under another name (older layouts) goes only after the new one is in place.
        if let oldStored, let oldURL = storage.existingPodcastFileURL(for: oldStored),
           oldURL.resolvingSymlinksInPath() != destination.resolvingSymlinksInPath() {
            try? fm.removeItem(at: oldURL)
        }
        return storage.makeRelative(destination) ?? destination.path
    }

    // MARK: - Sync hooks

    /// The bridge finished a sync pass.
    func syncDidFinish(pulled: Bool) async {
        if pulled { await refreshAIStatus() }
        await recheckWaiting()
        await recheckPendingMarks()
        await runUpgradePass()
        ensureLoop()
    }

    // MARK: - Periodic re-checks

    private var hasPendingWork: Bool {
        !waitingIDs.isEmpty || !pendingUpgradeIDs.isEmpty || !upgradeTasks.isEmpty || !episodesAwaitingMarks().isEmpty
    }

    /// One loop, only while something is waiting; it ends when nothing is.
    func ensureLoop() {
        guard loopTask == nil, accounts.isConnected, hasPendingWork else { return }
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.loopInterval))
                guard let self, !Task.isCancelled else { return }
                if self.isAppActive() {
                    await self.recheckWaiting()
                    await self.recheckPendingMarks()
                    await self.runUpgradePass()
                }
                if !self.hasPendingWork {
                    self.loopTask = nil
                    return
                }
            }
        }
    }

    private func fetchEpisode(_ id: UUID) -> Episode? {
        let request = Episode.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        return (try? context.fetch(request))?.first
    }
}
