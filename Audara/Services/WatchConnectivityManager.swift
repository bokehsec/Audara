import Foundation
import UIKit
import os
@preconcurrency import WatchConnectivity
import Combine
import CoreData

enum PlaybackRestoreContentType: String, Codable, Equatable {
    case audiobook
    case podcastEpisode

    init?(messageValue rawValue: String) {
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "audiobook":
            self = .audiobook
        case "podcastepisode", "podcast_episode", "podcast-episode":
            self = .podcastEpisode
        default:
            return nil
        }
    }

    static func from(playableType: PlayableType) -> PlaybackRestoreContentType {
        switch playableType {
        case .audiobook:
            return .audiobook
        case .podcastEpisode:
            return .podcastEpisode
        }
    }
}

struct PlaybackRestoreContext: Codable, Equatable {
    let contentID: UUID
    let contentType: PlaybackRestoreContentType
    let position: TimeInterval
    let updatedAt: TimeInterval
    let title: String?
}

final class PlaybackRestorationCoordinator {
    static let shared = PlaybackRestorationCoordinator()

    static let storageKey = "phone_playback_restore_context_v1"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func storedContext() -> PlaybackRestoreContext? {
        guard let data = defaults.data(forKey: Self.storageKey) else { return nil }
        return try? JSONDecoder().decode(PlaybackRestoreContext.self, from: data)
    }

    func persist(playable: (any Playable)?, position: TimeInterval? = nil, updatedAt: TimeInterval = Date().timeIntervalSince1970) {
        guard let playable else { return }
        let context = PlaybackRestoreContext(
            contentID: playable.playableId,
            contentType: PlaybackRestoreContentType.from(playableType: playable.playableType),
            position: max(0, position ?? playable.playableCurrentTime),
            updatedAt: updatedAt,
            title: playable.playableTitle
        )
        persist(context: context)
    }

    func persist(context: PlaybackRestoreContext) {
        guard let data = try? JSONEncoder().encode(context) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    nonisolated static func requestedContext(from message: [String: Any], fallback: PlaybackRestoreContext?) -> PlaybackRestoreContext? {
        guard
            let contentIDString = message["contentId"] as? String,
            let contentID = UUID(uuidString: contentIDString),
            let rawContentType = message["contentType"] as? String,
            let contentType = PlaybackRestoreContentType(messageValue: rawContentType)
        else {
            return fallback
        }

        // The stored context describes whatever the phone played last. Its values only apply
        // when the Watch asked for that same item; a tap on another item (Continue Listening,
        // On Deck, Playlists) carries no position, and item A's position must not land on item B.
        let sameItemFallback = fallback.flatMap {
            $0.contentID == contentID && $0.contentType == contentType ? $0 : nil
        }

        let requestedPosition: TimeInterval = messagePosition(from: message) ?? sameItemFallback?.position ?? 0

        let updatedAt: TimeInterval = {
            if let timestamp = message["timestamp"] as? Double { return timestamp }
            if let timestamp = message["sentAt"] as? Double { return timestamp }
            return sameItemFallback?.updatedAt ?? Date().timeIntervalSince1970
        }()

        let title = (message["contentTitle"] as? String) ?? sameItemFallback?.title

        return PlaybackRestoreContext(
            contentID: contentID,
            contentType: contentType,
            position: requestedPosition,
            updatedAt: updatedAt,
            title: title
        )
    }

    /// The position a play message carries itself, if any.
    nonisolated static func messagePosition(from message: [String: Any]) -> TimeInterval? {
        if let position = message["currentTime"] as? Double { return max(0, position) }
        if let position = message["position"] as? Double { return max(0, position) }
        return nil
    }

    /// Where a restored item starts. Only a position the play message itself names for this
    /// item may move it past its own saved position; otherwise the item's saved position wins.
    nonisolated static func restoreStartPosition(
        savedPosition: TimeInterval,
        message: [String: Any],
        context: PlaybackRestoreContext
    ) -> TimeInterval {
        guard let requested = messagePosition(forRequestedItemIn: message, context: context) else {
            return max(0, savedPosition)
        }
        return max(savedPosition, requested)
    }

    /// The message's own position, when the message names the item being restored.
    nonisolated private static func messagePosition(
        forRequestedItemIn message: [String: Any],
        context: PlaybackRestoreContext
    ) -> TimeInterval? {
        guard let idString = message["contentId"] as? String,
              UUID(uuidString: idString) == context.contentID,
              let rawType = message["contentType"] as? String,
              PlaybackRestoreContentType(messageValue: rawType) == context.contentType else {
            return nil
        }
        return messagePosition(from: message)
    }

    @discardableResult
    @MainActor
    func restoreAndPlay(from message: [String: Any]? = nil) async -> Bool {
        let audioManager = AudioManager.shared
        let resolvedContext = Self.requestedContext(from: message ?? [:], fallback: storedContext())

        if let currentPlayable = audioManager.currentPlayable,
           audioManager.hasPreparedPlayer,
           let resolvedContext,
           currentPlayable.playableId == resolvedContext.contentID,
           PlaybackRestoreContentType.from(playableType: currentPlayable.playableType) == resolvedContext.contentType {
            // The loaded player already holds this item's position; only a position the
            // message itself names may move it.
            let requested = Self.messagePosition(forRequestedItemIn: message ?? [:], context: resolvedContext)
            if let requested, requested > 0, abs(audioManager.currentTime - requested) > 1.0 {
                audioManager.seek(to: requested)
            }
            audioManager.play()
            persist(playable: currentPlayable, position: max(audioManager.currentTime, requested ?? 0))
            return true
        }

        if let currentPlayable = audioManager.currentPlayable, audioManager.hasPreparedPlayer, resolvedContext == nil {
            audioManager.play()
            persist(playable: currentPlayable, position: audioManager.currentTime)
            return true
        }

        guard let resolvedContext, let playable = fetchPlayable(for: resolvedContext) else {
            return false
        }

        let loadResult = await audioManager.loadPlayable(playable)
        guard case .success = loadResult else {
            return false
        }

        let targetPosition = Self.restoreStartPosition(
            savedPosition: playable.playableCurrentTime,
            message: message ?? [:],
            context: resolvedContext
        )
        if targetPosition > 0 {
            audioManager.seek(to: targetPosition)
        }
        audioManager.play()
        persist(playable: audioManager.currentPlayable ?? playable, position: targetPosition, updatedAt: resolvedContext.updatedAt)
        return true
    }

    @MainActor
    private func fetchPlayable(for context: PlaybackRestoreContext) -> (any Playable)? {
        let viewContext = PersistenceController.shared.viewContext

        switch context.contentType {
        case .audiobook:
            let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "id == %@", context.contentID as CVarArg)
            return try? viewContext.fetch(request).first
        case .podcastEpisode:
            let request: NSFetchRequest<Episode> = Episode.fetchRequest()
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "id == %@", context.contentID as CVarArg)
            return try? viewContext.fetch(request).first
        }
    }
}

// Enhanced WatchConnectivityManager for Phase 1 testing
@MainActor
class WatchConnectivityManager: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = WatchConnectivityManager()
    
    // Watch connectivity state
    enum WatchState: CustomStringConvertible {
        case notSupported
        case notActivated
        case appNotInstalled
        case notReachable
        case ready

        var canSync: Bool {
            switch self {
            case .ready, .notReachable:
                return true
            default:
                return false
            }
        }

        var description: String {
            switch self {
            case .notSupported: return "notSupported"
            case .notActivated: return "notActivated"
            case .appNotInstalled: return "appNotInstalled"
            case .notReachable: return "notReachable"
            case .ready: return "ready"
            }
        }
    }
    
    @Published var isWatchAppInstalled = false
    @Published var isWatchReachable = false
    @Published private(set) var watchState: WatchState = .notSupported

    /// Expose session for WatchSyncCoordinator (single source of truth)
    internal private(set) var session: WCSession?
    private var cancellables = Set<AnyCancellable>()
    private var lastTimeUpdateSent: TimeInterval = 0
    private var lastTimeValueSent: TimeInterval = -1
    private var messageSeq: Int64 = 0
    private let sessionEpoch: String = UUID().uuidString
    private var lastIsPlayingSent: Bool? = nil
    private var lastInitialSyncSentAt: TimeInterval = 0
    private let initialSyncCooldown: TimeInterval = 30.0 // minimum seconds between full initial syncs
    private var lastContextSentAt: TimeInterval = 0
    private var lastContextHash: String = ""
    private var lastNotificationProcessedAt: TimeInterval = 0
    private let notificationDebounceInterval: TimeInterval = 0.2 // 200ms debounce
    private var lastRealtimeStatusSentAt: TimeInterval = 0
    private let realtimeStatusThrottle: TimeInterval = 0.4

    // Reachability debounce — mirrors Watch-side pattern in WatchViewModel+Transfers.swift
    // BLE causes rapid isReachable flaps; debouncing prevents thrashing of initial sync,
    // orphan scavenging, and tick floods.
    private var unreachableDebounceWorkItem: DispatchWorkItem?
    private let unreachableDebounceInterval: TimeInterval = 5.0 // seconds before treating unreachable as real
    private var lastReachabilityChangeAt: TimeInterval = 0 // tracks flap window for orphan scavenging guard
    private var artworkCache: [String: String] = [:] // audiobookId -> base64

    // Serialization caches to avoid repeated Core Data fetches
    private struct SerializedAudiobookData {
        let chapters: [[String: Any]]
        let segments: [[String: Any]]
        let bookmarks: [[String: Any]]
        let timestamp: TimeInterval

        func isStale(maxAge: TimeInterval = 5.0) -> Bool {
            Date().timeIntervalSince1970 - timestamp > maxAge
        }
    }
    private var serializationCache: [String: SerializedAudiobookData] = [:] // audiobookId -> cached data

    private struct CachedSegmentChecksum {
        let fileSize: Int64
        let modificationTime: TimeInterval
        let checksum: String
    }
    private var segmentChecksumCache: [String: CachedSegmentChecksum] = [:] // segmentId -> cached checksum

    private let artworkCacheQueue = DispatchQueue(label: "com.audara.artwork", qos: .utility)
    private let watchSyncQueue = DispatchQueue(label: "com.audara.watch-sync", qos: .userInitiated)
    private let logTiming = Logger(subsystem: "com.audara.app", category: "phone_timing")
    private let logConn = Logger(subsystem: "com.audara.app", category: "connectivity")

    // Background delivery fallback (transferUserInfo) state
    private var lastUserInfoHash: String = ""
    private var lastUserInfoSentAt: TimeInterval = 0
    private let userInfoThrottle: TimeInterval = 3.0

    private enum SyncedContentType: String {
        case audiobook
        case podcastEpisode
    }

    private struct ProgressCandidate {
        let contentID: UUID
        let contentType: SyncedContentType
        let position: Double
        let positionUpdatedAt: TimeInterval
        let isPlaying: Bool
        let playbackMode: String?
    }

    nonisolated private static func audiobookProgressTimestampKey(for id: UUID) -> String {
        "phone_position_updated_\(id.uuidString)"
    }

    nonisolated private static func episodeProgressTimestampKey(for id: UUID) -> String {
        "phone_episode_position_updated_\(id.uuidString)"
    }

    nonisolated static func recordAudiobookProgressTimestamp(for id: UUID, at timestamp: TimeInterval = Date().timeIntervalSince1970) {
        UserDefaults.standard.set(timestamp, forKey: audiobookProgressTimestampKey(for: id))
        // Every committed phone/Watch audiobook progress change passes here with its original
        // time; Storyteller-linked books queue it for delivery (ordinary books are ignored).
        if StorytellerAccountStore.shared.isConnected {
            StorytellerProgressBridge.noteProgressEvent(audiobookID: id, at: timestamp)
        }
    }

    nonisolated static func recordEpisodeProgressTimestamp(for id: UUID, at timestamp: TimeInterval = Date().timeIntervalSince1970) {
        UserDefaults.standard.set(timestamp, forKey: episodeProgressTimestampKey(for: id))
    }

    static func audiobookProgressTimestamp(for id: UUID) -> TimeInterval {
        UserDefaults.standard.double(forKey: audiobookProgressTimestampKey(for: id))
    }

    static func episodeProgressTimestamp(for id: UUID) -> TimeInterval {
        UserDefaults.standard.double(forKey: episodeProgressTimestampKey(for: id))
    }
    
    // MARK: - Lane-based Protocol
    
    enum SyncLane: String, CaseIterable {
        case playbackTick = "tick"        // Frequent: isPlaying, rate, time, duration, chapterIndex
        case changeEvent = "change"       // On-demand: rate/sleep/seek changes with timing
        case metadataSnapshot = "snapshot" // Rare: full audiobook metadata
        
        var throttleInterval: TimeInterval {
            switch self {
            case .playbackTick: return 2.0      // Every 2s while playing
            case .changeEvent: return 0.5       // Max 2/sec for changes
            case .metadataSnapshot: return 5.0  // Max 1 per 5s for metadata
            }
        }
    }
    
    // Per-lane sequence tracking
    private var laneSequences: [SyncLane: Int64] = [:]
    private var lastLaneSentAt: [SyncLane: TimeInterval] = [:]
    private var lastLanePayloadHash: [SyncLane: String] = [:]
    
    // Lane metrics for monitoring
    private var laneMetrics: [SyncLane: LaneMetrics] = [:]
    
    private struct LaneMetrics {
        var messagesSent: Int = 0
        var bytesApprox: Int = 0
        var lastSentAt: TimeInterval = 0
        var dedupeSkips: Int = 0
        var throttleSkips: Int = 0
        
        mutating func recordSent(payloadSize: Int) {
            messagesSent += 1
            bytesApprox += payloadSize
            lastSentAt = Date().timeIntervalSince1970
        }
        
        mutating func recordSkipped(reason: String) {
            if reason == "throttle" { throttleSkips += 1 }
            if reason == "dedupe" { dedupeSkips += 1 }
        }
    }
    
    // Last-sent state for deduplication
    private var lastTickState: TickState?
    private var lastChangeState: ChangeState?

    // Continue Listening cache — rebuilt from Core Data at most every 30s
    private var cachedContinueListeningPayload: [[String: Any]] = []
    private var continueListeningCacheBuiltAt: TimeInterval = 0
    private let continueListeningCacheTTL: TimeInterval = 30

    // On Deck cache — rebuilt from Core Data at most every 60s
    private var cachedOnDeckPayload: [[String: Any]] = []
    private var onDeckCacheBuiltAt: TimeInterval = 0
    private let onDeckCacheTTL: TimeInterval = 60

    // Playlists cache — rebuilt from Core Data at most every 60s
    private var cachedPlaylistsPayload: [[String: Any]] = []
    private var playlistsCacheBuiltAt: TimeInterval = 0
    private let playlistsCacheTTL: TimeInterval = 60

    // Synced-content (explicit shouldSyncToWatch) cache — rebuilt from Core Data at most every 60s
    private var cachedSyncedContentPayload: [String: Any] = [:]
    private var syncedContentCacheBuiltAt: TimeInterval = 0
    private let syncedContentCacheTTL: TimeInterval = 60
    
    private struct TickState: Equatable {
        let isPlaying: Bool
        let playbackRate: Float
        let currentTime: TimeInterval
        let duration: TimeInterval
        let chapterIndex: Int?
    }
    
    private struct ChangeState: Equatable {
        let playbackRate: Float?
        let sleepTimerActive: Bool?
        let sleepTimerRemaining: TimeInterval?
        let seekTime: TimeInterval?
    }
    
    override init() {
        super.init()
        logConn.info("WatchConnectivityManager initialized")

        // Check feature flag before initializing Watch connectivity
        guard FeatureFlags.watchSyncEnabled else {
            logConn.info("WatchConnectivityManager: Watch sync disabled by feature flag")
            watchState = .notSupported
            return
        }

        startSession()

        // Initialize WatchSyncCoordinator for file transfer management
        _ = WatchSyncCoordinator.shared

        // Listen for audiobook changes to send to Watch
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(audiobookChanged),
            name: .audiobookChanged,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(bookmarkContextDidSave),
            name: Notification.Name.NSManagedObjectContextDidSave,
            object: nil
        )

        // Listen for playback status changes
        setupPlaybackObservers()
    }

    deinit {
        // Defensive cleanup in case lifecycle changes in the future
        NotificationCenter.default.removeObserver(self)
    }
    
    private func startSession() {
        if WCSession.isSupported() {
            session = WCSession.default
            session?.delegate = self
            
            // Check initial application context
            let initialContext = session?.applicationContext ?? [:]
            if initialContext.isEmpty {
                logConn.info("Initial application context is empty - will set default context after activation")
            } else {
                logConn.info("Found existing application context with \(initialContext.keys.count) keys")
            }
            
            session?.activate()
            logConn.info("WCSession starting…")
        } else {
            logConn.error("WatchConnectivity not supported")
        }
    }
    
    @objc private func audiobookChanged(_ notification: Notification) {
        guard let audiobook = notification.object as? Audiobook else { return }
        sendAudiobookToWatch(audiobook)
    }

    @objc private func bookmarkContextDidSave(_ notification: Notification) {
        guard let context = notification.object as? NSManagedObjectContext,
              context.persistentStoreCoordinator === PersistenceController.shared.container.persistentStoreCoordinator
        else { return }

        let inserted = notification.userInfo?[NSInsertedObjectsKey] as? Set<NSManagedObject> ?? []
        let updated = notification.userInfo?[NSUpdatedObjectsKey] as? Set<NSManagedObject> ?? []
        let deleted = notification.userInfo?[NSDeletedObjectsKey] as? Set<NSManagedObject> ?? []
        let audiobookIDs = Self.audiobookIDsAffectedByBookmarkChanges(
            inserted: inserted,
            updated: updated,
            deleted: deleted
        )

        refreshAudiobookBookmarkMetadata(for: audiobookIDs, reason: "bookmarkContextDidSave")
    }

    static func audiobookIDsAffectedByBookmarkChanges(
        inserted: Set<NSManagedObject>,
        updated: Set<NSManagedObject>,
        deleted: Set<NSManagedObject>
    ) -> Set<UUID> {
        inserted.union(updated).union(deleted).reduce(into: Set<UUID>()) { ids, object in
            guard object.entity.name == "Bookmark" else { return }

            if let audiobook = object.value(forKey: "audiobook") as? Audiobook,
               let id = audiobook.id {
                ids.insert(id)
                return
            }

            if let audiobook = object.committedValues(forKeys: ["audiobook"])["audiobook"] as? Audiobook,
               let id = audiobook.id {
                ids.insert(id)
            }
        }
    }
    
    private func sendAudiobookToWatch(_ audiobook: Audiobook) {
        // Early exit if Watch app not installed
        guard let session = session, session.isWatchAppInstalled else { return }
        
        // Send metadata snapshot when audiobook changes
        #if DEBUG
        print("📱 Sending audiobook metadata snapshot: '\(audiobook.title ?? "Unknown")'")
        #endif
        sendSnapshot(for: audiobook, force: true)
    }
    
    private func setupPlaybackObservers() {
        // Observe AudioManager for real-time updates using traditional NotificationCenter
        // This avoids KVO-related crashes
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioPlayerStateChanged(_:)),
            name: .audioPlayerStateChanged,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidResumeActive),
            name: .appDidResumeActive,
            object: nil
        )
    }
    
    // Track previous state to detect actual changes
    private var lastIsPlaying: Bool?
    private var lastPlaybackRate: Float?
    private var lastSleepTimerActive: Bool?

    static func playbackUpdatesAvailable(
        featureEnabled: Bool,
        isSessionSupported: Bool,
        hasSession: Bool,
        isWatchAppInstalled: Bool
    ) -> Bool {
        featureEnabled && isSessionSupported && hasSession && isWatchAppInstalled
    }

    var canSendPlaybackUpdates: Bool {
        Self.playbackUpdatesAvailable(
            featureEnabled: FeatureFlags.watchSyncEnabled,
            isSessionSupported: WCSession.isSupported(),
            hasSession: session != nil,
            isWatchAppInstalled: session?.isWatchAppInstalled == true
        )
    }

    @objc private func handleAudioPlayerStateChanged(_ notification: Notification) {
        _ = handleAudioPlayerStateChange(userInfo: notification.userInfo)
    }

    @objc private func handleAppDidEnterBackground() {
        stopDriftSync()
    }

    @objc private func handleAppDidResumeActive() {
        startDriftSyncIfNeeded()
    }

    @discardableResult
    func handleAudioPlayerStateChange(userInfo: [AnyHashable: Any]?) -> Bool {
        guard canSendPlaybackUpdates else { return false }
        guard let userInfo else {
            #if DEBUG
            print("📱 handleAudioPlayerStateChanged: no userInfo")
            #endif
            return false
        }

        // EVENT-DRIVEN SYNC: Only sync on actual value changes, not repeated identical values
        var hasMeaningfulChange = false
        var changeDescription = ""

        // 1. Play/Pause state changes - send tick for state changes
        if let isPlaying = userInfo["isPlaying"] as? Bool {
            if lastIsPlaying != isPlaying {
                #if DEBUG
                print("📱 EVENT-DRIVEN: Play state changed \(lastIsPlaying?.description ?? "nil") → \(isPlaying)")
                #endif
                sendTick(force: true) // Force immediate tick on state change

                // Manage drift sync based on playback state
                if isPlaying {
                    startDriftSyncIfNeeded()
                } else {
                    stopDriftSync()
                }

                lastIsPlaying = isPlaying
                hasMeaningfulChange = true
                changeDescription += "play/pause "
            }
        }

        // 2. Playback rate changes - send change event
        if let playbackRate = userInfo["playbackRate"] as? Float {
            if lastPlaybackRate != playbackRate {
                #if DEBUG
                print("📱 EVENT-DRIVEN: Rate changed \(lastPlaybackRate?.description ?? "nil") → \(playbackRate)x")
                #endif
                sendChangeEvent(playbackRate: playbackRate, force: true)
                lastPlaybackRate = playbackRate
                hasMeaningfulChange = true
                changeDescription += "rate "
            }
        }

        // 3. Sleep timer changes - send change event
        if let sleepTimerActive = userInfo["sleepTimerActive"] as? Bool {
            if lastSleepTimerActive != sleepTimerActive {
                #if DEBUG
                print("📱 EVENT-DRIVEN: Sleep timer changed \(lastSleepTimerActive?.description ?? "nil") → \(sleepTimerActive)")
                #endif
                let remaining = AudioManager.shared.sleepTimerRemaining
                sendChangeEvent(sleepTimerActive: sleepTimerActive, sleepTimerRemaining: remaining, force: true)
                lastSleepTimerActive = sleepTimerActive
                hasMeaningfulChange = true
                changeDescription += "sleep "
            }
        }

        // 4. Eliminated continuous time updates - watch calculates its own progress

        if hasMeaningfulChange {
            #if DEBUG
            print("📱 EVENT-DRIVEN: Synced meaningful changes: \(changeDescription)")
            #endif
        }
        // No longer syncing routine time updates - watch handles timing locally with anchor points
        return true
    }
    
    private func nextSeq() -> Int64 { messageSeq &+= 1; return messageSeq }

    private func sendPlaybackStatus(isPlaying: Bool, includeTimingData: Bool = false, cause: String = "stateChange") {
        guard canSendPlaybackUpdates else { return }
        
        #if DEBUG
        print("📱 sendPlaybackStatus: isPlaying=\(isPlaying), includeTimingData=\(includeTimingData)")
        #endif
        let audioManager = AudioManager.shared
        // Coalesce duplicate state-only pushes
        let force = (cause == "watchAction" || cause == "initialSync")
        if !force, let last = lastIsPlayingSent, last == isPlaying, !includeTimingData {
            return
        }
        lastIsPlayingSent = isPlaying
        // Prepare shared payload once so seq stays consistent across transports
        // Build minimal or full context depending on cause
        let includeAudiobook = (cause == "initialSync")
        let context = buildContext(includeTiming: includeTimingData, includeAudiobook: includeAudiobook)
        let timingInfo = includeTimingData ? " with timing at \(Int(audioManager.currentTime))s" : ""
        logTiming.info("playbackStatus(context) isPlaying=\(isPlaying), includeTiming=\(includeTimingData), t=\(audioManager.currentTime, privacy: .public)")
        pushApplicationContext(includeTiming: includeTimingData, throttleSeconds: 0, includeAudiobook: includeAudiobook, context: context)
        // REMOVED: sendRealtimePlaybackStatusIfNeeded - use applicationContext for reliability
        #if DEBUG
        print("📱 Pushed playback status via applicationContext: \(isPlaying)\(timingInfo)")
        #endif
    }
    
    func sendTimeUpdate(currentTime: TimeInterval) {
        let now = Date().timeIntervalSince1970
        let _ = AudioManager.shared
        
        // Detect significant time jumps (seeks)
        let timeDelta = abs(currentTime - lastTimeValueSent)
        
        if lastTimeValueSent >= 0 && timeDelta >= 5.0 {
            // Large time jump - send as change event with seek time
            sendChangeEvent(seekTime: currentTime, force: true)
        } else {
            // Regular playback - send tick (throttled automatically)
            sendTick()
        }
        
        lastTimeUpdateSent = now
        lastTimeValueSent = currentTime
    }
    
    private func sendPlaybackRateUpdate(rate: Float) {
        // DEPRECATED: Use sendChangeEvent instead
        sendChangeEvent(playbackRate: rate, force: true)
    }

    func syncSeekOperation(to time: TimeInterval) {
        // EVENT-DRIVEN: Send seek as change event
        #if DEBUG
        print("📱 Syncing seek operation to watch: \(time)s")
        #endif
        sendChangeEvent(seekTime: time, force: true)
    }

    // MARK: - Optional Periodic Sync for Drift Prevention
    private var driftSyncTimer: Timer?
    private let driftSyncInterval: TimeInterval = 15.0  // Every 15 seconds (faster correction)
    private let driftThreshold: TimeInterval = 2.0     // Only sync if >2s difference

    func startDriftSyncIfNeeded() {
        // Only start drift sync if playing and in remote mode scenario
        guard AudioManager.shared.isPlaying else { return }
        guard UIApplication.shared.applicationState == .active else { return }

        driftSyncTimer?.invalidate()
        driftSyncTimer = Timer.scheduledTimer(withTimeInterval: driftSyncInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkAndSyncDrift()
            }
        }
        #if DEBUG
        print("📱 Started gentle drift sync timer (every \(Int(driftSyncInterval))s)")
        #endif
    }

    func stopDriftSync() {
        driftSyncTimer?.invalidate()
        driftSyncTimer = nil
        #if DEBUG
        print("📱 Stopped drift sync timer")
        #endif
    }

    private func checkAndSyncDrift() {
        // Low-priority background sync to prevent drift
        // Only sync if there might be meaningful drift
        #if DEBUG
        print("📱 Checking for drift (gentle periodic sync)")
        #endif
        sendTick(force: false) // Send drift correction tick (throttled)
    }
    
    private func serializeChapters(for audiobook: Audiobook) async -> [[String: Any]] {
        let stored = audiobook.storedChapters
        if !stored.isEmpty {
            return stored.map { ch in
                [
                    "id": (ch.id ?? UUID()).uuidString,
                    "title": ch.title ?? "",
                    "startTime": ch.startTime,
                    "duration": ch.duration
                ]
            }
        }
        guard let fileURL = audiobook.fileURL else {
            #if DEBUG
            print("📱 No file URL for chapter serialization")
            #endif
            return []
        }
        let chapterInfos = await AudioManager.shared.loadChaptersAsync(for: fileURL)
        guard !chapterInfos.isEmpty else {
            #if DEBUG
            print("📱 No chapters in file metadata for \(audiobook.title ?? "Unknown")")
            #endif
            return []
        }
        #if DEBUG
        print("📱 Serializing \(chapterInfos.count) real chapters for \(audiobook.title ?? "Unknown")")
        #endif
        return chapterInfos.map { ch in
            [
                "id": UUID().uuidString,
                "title": ch.title ?? "",
                "startTime": ch.time,
                "duration": 0.0
            ]
        }
    }

    private func artworkBase64(for audiobook: Audiobook,
                               maxDimension: CGFloat = 256,
                               jpegQuality: CGFloat = 0.7,
                               maxBytes: Int = 100 * 1024) -> String {
        guard let audiobookId = audiobook.id?.uuidString else { return "" }

        // Cache check — safe: @MainActor-isolated dict
        if let cached = artworkCache[audiobookId] {
            return cached
        }

        guard let data = audiobook.artwork, let image = UIImage(data: data) else { return "" }

        // UIGraphicsImageRenderer must run on the main thread; this method is @MainActor-isolated.
        let originalSize = image.size
        let scale = min(maxDimension / max(originalSize.width, originalSize.height), 1.0)
        let targetSize = CGSize(width: floor(originalSize.width * scale), height: floor(originalSize.height * scale))
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: targetSize)) }

        // Try different compression qualities to stay under maxBytes
        let qualities: [CGFloat] = [jpegQuality, 0.6, 0.5, 0.4, 0.35]
        for quality in qualities {
            if let compressed = resized.jpegData(compressionQuality: quality),
               compressed.count <= maxBytes {
                let base64 = compressed.base64EncodedString()
                artworkCache[audiobookId] = base64
                return base64
            }
        }

        // Fallback - use original data compressed
        if let fallback = resized.jpegData(compressionQuality: 0.2) {
            let base64 = fallback.base64EncodedString()
            artworkCache[audiobookId] = base64
            return base64
        }

        return ""
    }
    
    // MARK: - WCSessionDelegate
    
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        DispatchQueue.main.async {
            if let error = error {
                self.logConn.error("Session activation failed: \(error.localizedDescription)")
            } else {
                self.logConn.info("Session activated with state: \(activationState.rawValue)")
                self.updateConnectionStatus()
                
                // Ensure application context is set after successful activation
        if activationState == .activated {
                    let currentContext = session.applicationContext
                    if currentContext.isEmpty {
                        self.logConn.info("Setting initial context after activation")
                        // Send initial tick to establish context
                        self.sendTick(force: true)
                    } else {
                        self.logConn.debug("Application context already exists after activation with \(currentContext.keys.count) keys")
                    }
                    PlaybackSpeedSync.sendToWatch()
                    WatchAdRangesSync.sendToWatch()
                }
            }
            
            // Forward to WatchSyncCoordinator
            WatchSyncCoordinator.shared.handleSessionActivation(activationState: activationState, error: error)
        }
    }
    
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        logConn.info("Session became inactive")
    }
    
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        logConn.info("Session deactivated")
        // Re-activate the session for the next app launch
        session.activate()
    }
    
    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        DispatchQueue.main.async {
            let now = Date().timeIntervalSince1970
            self.lastReachabilityChangeAt = now

            if session.isReachable {
                // Cancel any pending "unreachable" debounce — connection recovered
                self.unreachableDebounceWorkItem?.cancel()
                self.unreachableDebounceWorkItem = nil

                // Update state immediately on reachable (matches Watch-side pattern)
                self.updateConnectionStatus()

                // Forward to coordinator — but coordinator now guards orphan scavenging
                // during flap windows
                WatchSyncCoordinator.shared.handleReachabilityChange(isReachable: true, lastReachabilityChangeAt: now)

                self.logConn.debug("Reachability restored - sending fresh tick")
                self.sendTick(force: true)

                // Opportunistically pull the Watch's diagnostic log. Best-effort only:
                // the poller no-ops when capture is off or a request is already running,
                // and it never blocks or affects sync.
                WatchDiagnosticLogPoller.shared.handleWatchDidBecomeReachable()
            } else {
                // Debounce unreachable: BLE flaps cause momentary unreachable events.
                // Only treat as truly unreachable after a sustained gap, matching the
                // Watch-side 5-second debounce in WatchViewModel+Transfers.swift.
                self.unreachableDebounceWorkItem?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    self.logConn.debug("Reachability debounce elapsed — treating Watch as unreachable")
                    self.updateConnectionStatus()
                    WatchSyncCoordinator.shared.handleReachabilityChange(isReachable: false)
                }
                self.unreachableDebounceWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + self.unreachableDebounceInterval, execute: work)

                // Still update the published isWatchReachable immediately so UI reflects
                // the current session state, but don't trigger sync-disruptive actions.
                self.isWatchReachable = false
                if self.watchState == .ready {
                    self.watchState = .notReachable
                    self.logConn.info("📱 Watch state changed: ready → notReachable (debounced — sync actions delayed)")
                }
            }
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        DispatchQueue.main.async {
            let paired = session.isPaired
            let installed = session.isWatchAppInstalled
            self.logConn.info("📱 Watch state changed — paired=\(paired), appInstalled=\(installed)")
            self.updateConnectionStatus()

            if paired && installed {
                let now = Date().timeIntervalSince1970
                self.lastReachabilityChangeAt = now
                WatchSyncCoordinator.shared.handleReachabilityChange(isReachable: session.isReachable, lastReachabilityChangeAt: now)
            }
        }
    }
    
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String : Any]) {
        DispatchQueue.main.async {
            WatchSyncCoordinator.shared.noteWatchAppContact()
            self.logConn.debug("Received message from Watch: \(message)")
            if let action = message["action"] as? String, action == "requestStatus" {
                // Avoid duplicate status sends; reply-capable handler will respond
                self.logConn.debug("Ignoring non-reply requestStatus to avoid duplicates")
                return
            }
            Task { await self.handleWatchMessage(message) }
        }
    }

    // Reply-capable handler so Watch can show immediate feedback
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String : Any], replyHandler: @escaping ([String : Any]) -> Void) {
        DispatchQueue.main.async {
            WatchSyncCoordinator.shared.noteWatchAppContact()
            self.logConn.debug("Received replyable message from Watch: \(message)")
            // Acknowledge or reply per action
            guard let action = message["action"] as? String else { replyHandler([:]); return }
            switch action {
            case "requestAudioFile":
                replyHandler(["status": "ok"]) // Let Watch show "Sync requested"
                Task { await self.handleWatchMessage(message) }
            case "requestStatus":
                let reconciliation = self.reconcileProgressCandidateIfNeeded(from: message)
                let detailedStatus = self.generateDetailedSyncStatus(from: message)
                if let reconciliation {
                    var statusWithReconciliation = detailedStatus
                    statusWithReconciliation["progressReconciliation"] = reconciliation
                    replyHandler(self.buildStatusReply(for: action, diagnostics: statusWithReconciliation))
                } else {
                    replyHandler(self.buildStatusReply(for: action, diagnostics: detailedStatus))
                }
                // Send full sync on explicit status request
                self.sendSnapshot(force: true)
                self.sendTick(force: true)
            case "requestReconcile":
                Task { @MainActor in
                    var diagnostics = await WatchSyncCoordinator.shared.runFullWatchSyncReconcile(trigger: "watchManualTrigger")
                    diagnostics["status"] = "completed"
                    diagnostics["message"] = "Checked audiobooks and podcast episodes"
                    replyHandler(self.buildStatusReply(for: action, diagnostics: diagnostics))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        self.sendSnapshot(force: true)
                        self.sendTick(force: true)
                    }
                }
            case "requestStatusAndFix":
                // Combined status check + auto-fix if needed
                var detailedStatus = self.generateDetailedSyncStatus(from: message)
                if let reconciliation = self.reconcileProgressCandidateIfNeeded(from: message) {
                    detailedStatus["progressReconciliation"] = reconciliation
                }

                if Self.watchDiagnosticsNeedsAutoFix(detailedStatus) {
                    Task { @MainActor in
                        var responseStatus = await WatchSyncCoordinator.shared.runFullWatchSyncReconcile(trigger: "watchStatusAndFix")
                        responseStatus["status"] = "fixed"
                        responseStatus["autoReconciling"] = true
                        responseStatus["message"] = "Checked audiobooks and podcast episodes"
                        if let reconciliation = detailedStatus["progressReconciliation"] {
                            responseStatus["progressReconciliation"] = reconciliation
                        }
                        replyHandler(self.buildStatusReply(for: action, diagnostics: responseStatus))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                            self.sendSnapshot(force: true)
                            self.sendTick(force: true)
                        }
                    }
                } else {
                    detailedStatus["status"] = "healthy"
                    detailedStatus["message"] = "Audiobook and podcast sync lanes are healthy"
                    replyHandler(self.buildStatusReply(for: action, diagnostics: detailedStatus))
                }
            case "play", "playPause":
                // Async playback actions — must await before ACKing so Watch gets correct isPlaying
                Task { @MainActor [weak self] in
                    guard let self else {
                        replyHandler(["status": "error", "message": "deallocation"])
                        return
                    }
                    await self.handleWatchMessage(message)
                    replyHandler(self.buildControlActionAck(for: action))
                    self.sendTick() // Safety net tick with correct state
                }

            case "pause", "skipForward", "skipBackward", "seek", "setPlaybackRate", "startSleepTimer", "stopSleepTimer":
                // Synchronous actions — ACK immediately after performing
                Task { @MainActor in
                    await self.handleWatchMessage(message)
                    // Dual-shape ACK during compatibility window:
                    // - playback envelope for new Watch parser
                    // - mirrored top-level fields for legacy Watch parser
                    replyHandler(self.buildControlActionAck(for: action))
                    self.sendTick() // Send tick after watch actions (throttled)
                }
            case "clearSyncQueue":
                // Handle clear sync queue request from watch
                Task { await self.handleWatchMessage(message) }
                replyHandler(["status": "cleared", "message": "iPhone sync queue cleared"])

            case "requestLibrary":
                // Watch requesting list of audiobooks with sync states
                Task { @MainActor in
                    let libraryData = await self.generateLibraryData()
                    replyHandler(["audiobooks": libraryData])
                }

            case "requestOnDeck":
                // Watch requesting On Deck episode list from iPhone
                Task { @MainActor in
                    let onDeckData = await self.generateOnDeckData()
                    replyHandler(["episodes": onDeckData])
                }

            case "requestContinueListening":
                Task { @MainActor in
                    let continueListeningData = await self.generateContinueListeningData()
                    replyHandler(["items": continueListeningData])
                }

            case "requestPlaylists":
                Task { @MainActor in
                    replyHandler(["playlists": self.playlistsPayload()])
                }

            case "removeFromContinueListening":
                Task { @MainActor in
                    replyHandler(self.handleRemoveFromContinueListening(message))
                }

            case "markPlayed":
                Task { @MainActor in
                    replyHandler(self.handleMarkPlayedFromWatch(message))
                }

            case "removeFromQueue":
                Task { @MainActor in
                    replyHandler(self.handleRemoveFromQueueFromWatch(message))
                }

            case "toggleSync":
                // Watch requesting to toggle sync for an audiobook
                guard let audiobookIdString = message["audiobookId"] as? String,
                      let audiobookId = UUID(uuidString: audiobookIdString),
                      let shouldSync = message["shouldSync"] as? Bool else {
                    replyHandler(["status": "error", "message": "Invalid parameters"])
                    return
                }

                Task { @MainActor in
                    let context = PersistenceController.shared.container.viewContext
                    let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
                    request.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)

                    do {
                        if let audiobook = try context.fetch(request).first {
                            audiobook.shouldSyncToWatch = shouldSync

                            if shouldSync {
                                WatchSyncCoordinator.shared.enqueueTransfer(for: audiobook)
                                WatchSyncCoordinator.shared.requestTransferPump(reason: "watchToggleSync")
                            } else {
                                WatchSyncCoordinator.shared.cancelTransfer(for: audiobook)
                            }

                            try context.save()
                            replyHandler(["status": "ok"])
                        } else {
                            replyHandler(["status": "error", "message": "Audiobook not found"])
                        }
                    } catch {
                        replyHandler(["status": "error", "message": error.localizedDescription])
                    }
                }

            case "getBookTitle":
                // Watch requesting book title for display
                guard let bookIdString = message["bookId"] as? String,
                      let bookId = UUID(uuidString: bookIdString) else {
                    replyHandler(["title": "Unknown"])
                    return
                }

                Task { @MainActor in
                    let context = PersistenceController.shared.container.viewContext
                    let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
                    request.predicate = NSPredicate(format: "id == %@", bookId as CVarArg)

                    do {
                        if let audiobook = try context.fetch(request).first {
                            replyHandler(["title": audiobook.title ?? "Unknown"])
                        } else {
                            replyHandler(["title": "Unknown"])
                        }
                    } catch {
                        replyHandler(["title": "Unknown"])
                    }
                }

            case "requestEpisodeArtworkBackfill":
                replyHandler(self.buildEpisodeArtworkBackfillReply(from: message))

            default:
                Task { @MainActor in
                    await self.handleWatchMessage(message)
                    replyHandler(["status": "ok"]) // generic ack
                }
            }
        }
    }
    
    private func parseInt64Value(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber:
            return number.int64Value
        case let int as Int:
            return Int64(int)
        case let int64 as Int64:
            return int64
        case let int32 as Int32:
            return Int64(int32)
        case let string as String:
            return Int64(string)
        default:
            return nil
        }
    }

    private func buildEpisodeArtworkBackfillReply(from message: [String: Any]) -> [String: Any] {
        let idStrings = (message["episodeIds"] as? [String]) ?? []
        var requestedIDs: [UUID] = []
        requestedIDs.reserveCapacity(idStrings.count)

        for idString in idStrings {
            guard let id = UUID(uuidString: idString), !requestedIDs.contains(id) else { continue }
            requestedIDs.append(id)
        }

        guard !requestedIDs.isEmpty else {
            return [
                "status": "ok",
                "action": "requestEpisodeArtworkBackfill",
                "episodeArtwork": [],
                "requestedCount": 0,
                "returnedCount": 0,
                "timestamp": Date().timeIntervalSince1970
            ]
        }

        let context = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Episode>(entityName: "Episode")
        request.predicate = NSPredicate(format: "id IN %@", requestedIDs)
        request.fetchBatchSize = max(1, requestedIDs.count)

        let fetchedEpisodes: [Episode]
        do {
            fetchedEpisodes = try context.fetch(request)
        } catch {
            logConn.error("❌ Episode artwork backfill fetch failed: \(error.localizedDescription)")
            return [
                "status": "error",
                "action": "requestEpisodeArtworkBackfill",
                "message": error.localizedDescription,
                "episodeArtwork": [],
                "requestedCount": requestedIDs.count,
                "returnedCount": 0,
                "timestamp": Date().timeIntervalSince1970
            ]
        }

        var episodeByID: [UUID: Episode] = [:]
        episodeByID.reserveCapacity(fetchedEpisodes.count)
        for episode in fetchedEpisodes {
            if let id = episode.id {
                episodeByID[id] = episode
            }
        }

        var entries: [[String: Any]] = []
        entries.reserveCapacity(requestedIDs.count)
        for episodeID in requestedIDs {
            guard let episode = episodeByID[episodeID],
                  let artworkData = compactEpisodeArtworkData(for: episode) else {
                continue
            }
            entries.append([
                "episodeId": episodeID.uuidString,
                "artworkData": artworkData
            ])
        }

        return [
            "status": "ok",
            "action": "requestEpisodeArtworkBackfill",
            "episodeArtwork": entries,
            "requestedCount": requestedIDs.count,
            "returnedCount": entries.count,
            "timestamp": Date().timeIntervalSince1970
        ]
    }

    private func compactEpisodeArtworkData(
        for episode: Episode,
        maxDimension: CGFloat = 96,
        maxBytes: Int = 10 * 1024
    ) -> Data? {
        guard
            let sourceData = episode.playableArtwork ?? episode.podcast?.artworkData,
            let image = UIImage(data: sourceData)
        else {
            return nil
        }

        let originalSize = image.size
        guard originalSize.width > 0, originalSize.height > 0 else { return nil }

        let scale = min(maxDimension / max(originalSize.width, originalSize.height), 1.0)
        let targetSize = CGSize(
            width: max(1, floor(originalSize.width * scale)),
            height: max(1, floor(originalSize.height * scale))
        )

        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }

        for quality in [0.75, 0.6, 0.5, 0.4, 0.3] {
            if let compressed = resized.jpegData(compressionQuality: quality),
               compressed.count <= maxBytes {
                return compressed
            }
        }

        guard let fallback = resized.jpegData(compressionQuality: 0.2),
              fallback.count <= (maxBytes * 2) else {
            return nil
        }

        return fallback
    }

    /// Shared static variant used by `buildContinueListeningPayload` (nonisolated static context).
    nonisolated private static func compactArtworkData(
        from sourceData: Data?,
        maxDimension: CGFloat = 64,
        maxBytes: Int = 5 * 1024
    ) -> Data? {
        guard let sourceData,
              let image = UIImage(data: sourceData) else { return nil }
        let originalSize = image.size
        guard originalSize.width > 0, originalSize.height > 0 else { return nil }
        let scale = min(maxDimension / max(originalSize.width, originalSize.height), 1.0)
        let targetSize = CGSize(
            width: max(1, floor(originalSize.width * scale)),
            height: max(1, floor(originalSize.height * scale))
        )
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: targetSize)) }
        for quality in [0.75, 0.6, 0.5, 0.4, 0.3] {
            if let compressed = resized.jpegData(compressionQuality: quality),
               compressed.count <= maxBytes {
                return compressed
            }
        }
        return resized.jpegData(compressionQuality: 0.2)
    }

    private func buildControlActionAck(for action: String) -> [String: Any] {
        let playback = buildCanonicalPlaybackSnapshot(eventType: action)
        var ack: [String: Any] = [
            "status": "ok",
            "action": action,
            "playback": playback
        ]
        applyLegacyPlaybackMirror(from: playback, into: &ack)

        return ack
    }

    private func buildStatusReply(for action: String, diagnostics: [String: Any]) -> [String: Any] {
        let playback = buildCanonicalPlaybackSnapshot(eventType: action)
        var reply = diagnostics
        reply["action"] = action
        reply["playback"] = playback
        applyLegacyPlaybackMirror(from: playback, into: &reply)
        if reply["status"] == nil {
            reply["status"] = "ok"
        }
        return reply
    }

    static func watchDiagnosticsNeedsAutoFix(_ diagnostics: [String: Any]) -> Bool {
        if let requiresReconcile = diagnostics["requiresReconcile"] as? Bool {
            return requiresReconcile
        }
        guard let progress = diagnostics["combinedSyncProgress"] as? [String: Any] else {
            return false
        }
        if (progress["requiresReconcile"] as? Int ?? 0) > 0 { return true }

        let awaitingCount = progress["awaitingConfirmation"] as? Int ?? 0
        let queuedCount = progress["queued"] as? Int ?? 0
        let transferringCount = progress["transferring"] as? Int ?? 0
        let needsQueueCount = progress["needsQueue"] as? Int ?? 0
        let ineligibleCount = progress["ineligible"] as? Int ?? 0
        let missingLocalCount = progress["missingLocalFile"] as? Int ?? 0
        let downloadsAllowed = (progress["downloadsAllowed"] as? Int ?? 0) > 0

        return awaitingCount > 0
            || needsQueueCount > 0
            || ineligibleCount > 0
            || (queuedCount > 0 && transferringCount == 0)
            || (downloadsAllowed && missingLocalCount > 0)
    }

    private func applyLegacyPlaybackMirror(from playback: [String: Any], into payload: inout [String: Any]) {
        // Compatibility mirror for older Watch builds that only parse top-level keys.
        let mirroredKeys = [
            "isPlaying",
            "currentTime",
            "duration",
            "playbackRate",
            "accentColor",
            "skipForwardInterval",
            "skipBackwardInterval",
            "watchMaxSyncSpaceMB",
            "currentChapterIndex",
            "contentId",
            "contentType",
            "contentTitle",
            "contentSubtitle",
            "timestamp",
            "stateVersion",
            "sourceDevice",
            "eventType",
            "isExplicitSeek"
        ]
        for key in mirroredKeys {
            if let value = playback[key] {
                payload[key] = value
            }
        }
    }

    private func buildCanonicalPlaybackSnapshot(eventType: String) -> [String: Any] {
        let audioManager = AudioManager.shared
        var snapshot: [String: Any] = [
            "isPlaying": audioManager.isPlaying,
            "currentTime": audioManager.currentTime,
            "duration": audioManager.duration,
            "playbackRate": audioManager.playbackRate,
            "accentColor": currentAccentColorRawValue(),
            "skipForwardInterval": audioManager.skipForwardInterval,
            "skipBackwardInterval": audioManager.skipBackwardInterval,
            "watchMaxSyncSpaceMB": AppPreferences.watchMaxSyncSpaceMB(),
            "resumeRewindEnabled": AppPreferences.resumeRewindEnabled(),
            "resumeRewindThreshold": AppPreferences.resumeRewindThreshold(),
            "resumeRewindAmount": AppPreferences.resumeRewindAmount(),
            "timestamp": Date().timeIntervalSince1970,
            "stateVersion": nextSeq(),
            "sourceDevice": "phone",
            "eventType": eventType,
            "isExplicitSeek": ["seek", "skipForward", "skipBackward"].contains(eventType)
        ]

        appendCurrentContentMetadata(into: &snapshot, audioManager: audioManager)

        if let audiobook = audioManager.currentAudiobook,
           let audiobookId = audiobook.id {
            snapshot["contentId"] = audiobookId.uuidString
            snapshot["contentType"] = "audiobook"
            if let chapterIndex = getCurrentChapterIndex(for: audioManager.currentTime, audiobook: audiobook) {
                snapshot["currentChapterIndex"] = chapterIndex
            }
        }

        return snapshot
    }

    private func appendCurrentContentMetadata(into payload: inout [String: Any], audioManager: AudioManager) {
        if let audiobook = audioManager.currentAudiobook {
            payload["contentType"] = "audiobook"
            if let audiobookId = audiobook.id {
                payload["contentId"] = audiobookId.uuidString
            }
            if let title = audiobook.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                payload["contentTitle"] = title
            }
            if let author = audiobook.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
                payload["contentSubtitle"] = author
            }
            return
        }

        guard let playable = audioManager.currentPlayable else {
            payload["contentType"] = "none"
            return
        }

        payload["contentType"] = (playable.playableType == .audiobook) ? "audiobook" : "podcastEpisode"
        let title = playable.playableTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            payload["contentTitle"] = title
        }
        if let author = playable.playableAuthor?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            payload["contentSubtitle"] = author
        }

        if let episode = playable as? Episode {
            if let episodeId = episode.id {
                payload["contentId"] = episodeId.uuidString
            }
            if let podcastTitle = episode.podcast?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !podcastTitle.isEmpty {
                payload["contentSubtitle"] = podcastTitle
            }
            if let episodeTitle = episode.title?.trimmingCharacters(in: .whitespacesAndNewlines), !episodeTitle.isEmpty {
                payload["contentTitle"] = episodeTitle
            }
        }
    }

    private func parseProgressCandidate(from message: [String: Any]) -> ProgressCandidate? {
        guard let candidate = message["progressCandidate"] as? [String: Any],
              let contentIDString = candidate["contentId"] as? String,
              let contentID = UUID(uuidString: contentIDString),
              let contentTypeRaw = candidate["contentType"] as? String,
              let contentType = SyncedContentType(rawValue: contentTypeRaw),
              let position = candidate["position"] as? Double,
              let positionUpdatedAt = candidate["positionUpdatedAt"] as? Double else {
            return nil
        }

        let isPlaying = (candidate["isPlaying"] as? Bool) ?? false
        let playbackMode = candidate["playbackMode"] as? String
        return ProgressCandidate(
            contentID: contentID,
            contentType: contentType,
            position: position,
            positionUpdatedAt: positionUpdatedAt,
            isPlaying: isPlaying,
            playbackMode: playbackMode
        )
    }

    nonisolated private static func shouldAcceptIncomingProgress(
        candidatePosition: Double,
        candidateTimestamp: TimeInterval,
        localPosition: Double,
        localTimestamp: TimeInterval,
        localIsActivelyPlaying: Bool = false
    ) -> Bool {
        guard candidateTimestamp > 0 else { return false }
        guard localTimestamp > 0 else { return true }

        // When iPhone is actively playing, use much stricter acceptance criteria.
        // The iPhone's timestamp is only updated every ~1.8s (time observer throttle),
        // so Watch messages with fresh timestamps but stale positions would otherwise
        // be routinely accepted, corrupting the in-memory position.
        if localIsActivelyPlaying {
            // Require candidate timestamp to be at least 5s newer AND position to be ahead
            if candidateTimestamp > localTimestamp + 5.0 && candidatePosition > localPosition + 2.0 {
                return true
            }
            return false
        }

        if candidateTimestamp > localTimestamp + 0.25 {
            return true
        }

        if abs(candidateTimestamp - localTimestamp) <= 0.25 {
            return candidatePosition > localPosition + 1.0
        }

        return false
    }

    /// Whether a Watch "book finished" / "episode played" report should be applied. It runs the
    /// same newer-wins rule as position updates, so a finish that happened before newer phone
    /// listening (e.g. Watch finished offline, phone restarted the item, Watch reconnects) loses.
    ///
    /// `finishedAt` is the time the Watch says the item finished. Older Watch builds send no
    /// time for a finished book: the finish is then dated at the Watch's last progress report
    /// for that item, so it still applies unless the phone listened after that report. With no
    /// Watch report on record it is dated at arrival, as before.
    nonisolated static func shouldApplyWatchCompletion(
        finishedAt: TimeInterval?,
        lastWatchReportAt: TimeInterval?,
        localPosition: Double,
        localTimestamp: TimeInterval,
        localIsActivelyPlaying: Bool,
        now: TimeInterval
    ) -> Bool {
        let candidateTimestamp = finishedAt ?? lastWatchReportAt ?? now
        // A finish is ahead of any position, so a tie with the Watch's own final position
        // report (sent at the end, moments before the finish) still applies.
        return shouldAcceptIncomingProgress(
            candidatePosition: .greatestFiniteMagnitude,
            candidateTimestamp: candidateTimestamp,
            localPosition: localPosition,
            localTimestamp: localTimestamp,
            localIsActivelyPlaying: localIsActivelyPlaying
        )
    }

    private static func watchReportKey(for id: UUID) -> String {
        "watch_reported_progress_at_\(id.uuidString)"
    }

    /// Latest progress time the Watch reported for an item (accepted or not).
    static func recordWatchReportedProgress(for id: UUID, at timestamp: TimeInterval) {
        let key = watchReportKey(for: id)
        guard timestamp > UserDefaults.standard.double(forKey: key) else { return }
        UserDefaults.standard.set(timestamp, forKey: key)
    }

    static func watchReportedProgressTimestamp(for id: UUID) -> TimeInterval? {
        let value = UserDefaults.standard.double(forKey: watchReportKey(for: id))
        return value > 0 ? value : nil
    }

    /// A Watch position for the phone's loaded item won the newer-wins check. When the phone
    /// is paused, move its player there too, so Play resumes where the Watch left off instead
    /// of at the player's old spot (which would then be saved over the Watch's progress).
    /// A playing phone is never moved: AVPlayer is authoritative while it plays.
    static func applyAcceptedPosition(_ position: Double, to audioManager: AudioManager) {
        guard !audioManager.isPlaying else { return }
        audioManager.movePausedPlayer(to: position)
    }

    @discardableResult
    private func reconcileProgressCandidateIfNeeded(from message: [String: Any]) -> [String: Any]? {
        guard let candidate = parseProgressCandidate(from: message) else { return nil }
        let accepted = applyProgressCandidate(candidate, source: "requestStatus")
        return [
            "contentId": candidate.contentID.uuidString,
            "contentType": candidate.contentType.rawValue,
            "position": candidate.position,
            "positionUpdatedAt": candidate.positionUpdatedAt,
            "accepted": accepted
        ]
    }

    @discardableResult
    private func applyProgressCandidate(_ candidate: ProgressCandidate, source: String) -> Bool {
        let context = PersistenceController.shared.viewContext
        let progressDate = Date(timeIntervalSince1970: candidate.positionUpdatedAt)
        let audioManager = AudioManager.shared
        Self.recordWatchReportedProgress(for: candidate.contentID, at: candidate.positionUpdatedAt)

        switch candidate.contentType {
        case .audiobook:
            let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", candidate.contentID as CVarArg)
            request.fetchLimit = 1

            do {
                guard let audiobook = try context.fetch(request).first else {
                    logConn.warning("📱 Progress candidate audiobook not found: \(candidate.contentID.uuidString)")
                    return false
                }

                let localTimestamp = max(
                    Self.audiobookProgressTimestamp(for: candidate.contentID),
                    audiobook.lastPlayedDate?.timeIntervalSince1970 ?? 0
                )
                let localPosition = audiobook.currentTime
                let isActivelyPlayingThis = audioManager.currentAudiobook?.id == candidate.contentID && audioManager.isPlaying
                guard Self.shouldAcceptIncomingProgress(
                    candidatePosition: candidate.position,
                    candidateTimestamp: candidate.positionUpdatedAt,
                    localPosition: localPosition,
                    localTimestamp: localTimestamp,
                    localIsActivelyPlaying: isActivelyPlayingThis
                ) else {
                    logConn.info("📱 Rejected stale audiobook progress candidate from \(source) for \(candidate.contentID.uuidString)")
                    return false
                }

                audiobook.currentTime = candidate.position
                audiobook.lastPlayedDate = progressDate
                PersistenceController.shared.save()
                Self.recordAudiobookProgressTimestamp(for: candidate.contentID, at: candidate.positionUpdatedAt)

                if audioManager.currentAudiobook?.id == candidate.contentID {
                    // Only overwrite in-memory position when iPhone is NOT actively playing.
                    // During active playback, AVPlayer is the authoritative position source;
                    // overwriting currentTime here caused skip operations to jump to stale positions.
                    Self.applyAcceptedPosition(candidate.position, to: audioManager)
                    if candidate.isPlaying,
                       candidate.playbackMode == "local",
                       audioManager.isPlaying {
                        audioManager.pause()
                        MediaPlayerManager.shared.clearNowPlayingInfo()
                    }
                }

                logConn.info("📱 Accepted audiobook progress candidate from \(source): \(candidate.contentID.uuidString) @ \(candidate.position, privacy: .public)")
                return true
            } catch {
                logConn.error("📱 Failed to reconcile audiobook progress candidate: \(error.localizedDescription)")
                return false
            }

        case .podcastEpisode:
            let request = NSFetchRequest<Episode>(entityName: "Episode")
            request.predicate = NSPredicate(format: "id == %@", candidate.contentID as CVarArg)
            request.fetchLimit = 1

            do {
                guard let episode = try context.fetch(request).first else {
                    logConn.warning("📱 Progress candidate episode not found: \(candidate.contentID.uuidString)")
                    return false
                }

                let localTimestamp = max(
                    Self.episodeProgressTimestamp(for: candidate.contentID),
                    episode.playedDate?.timeIntervalSince1970 ?? 0
                )
                let localPosition = episode.currentTime
                let isActivelyPlayingThis: Bool = {
                    if let currentEpisode = audioManager.currentPlayable as? Episode {
                        return currentEpisode.id == candidate.contentID && audioManager.isPlaying
                    }
                    return false
                }()
                guard Self.shouldAcceptIncomingProgress(
                    candidatePosition: candidate.position,
                    candidateTimestamp: candidate.positionUpdatedAt,
                    localPosition: localPosition,
                    localTimestamp: localTimestamp,
                    localIsActivelyPlaying: isActivelyPlayingThis
                ) else {
                    logConn.info("📱 Rejected stale episode progress candidate from \(source) for \(candidate.contentID.uuidString)")
                    return false
                }

                episode.currentTime = candidate.position
                episode.playedDate = progressDate
                try context.save()
                Self.recordEpisodeProgressTimestamp(for: candidate.contentID, at: candidate.positionUpdatedAt)
                // Mirror the AudioManager progress-persist path: a Watch-driven
                // position write must refresh In-Progress smart playlists. The
                // center coalesces these to once per 5s and targets only
                // playlists depending on playbackProgress.
                SmartPlaylistInvalidationCenter.notifyFromAnyThread(.episodePlaybackProgress)

                if let currentEpisode = audioManager.currentPlayable as? Episode, currentEpisode.id == candidate.contentID {
                    // Only move the phone when it is NOT actively playing.
                    Self.applyAcceptedPosition(candidate.position, to: audioManager)
                }

                logConn.info("📱 Accepted episode progress candidate from \(source): \(candidate.contentID.uuidString) @ \(candidate.position, privacy: .public)")
                return true
            } catch {
                logConn.error("📱 Failed to reconcile episode progress candidate: \(error.localizedDescription)")
                return false
            }
        }
    }

    /// The item a Watch `updatePlaybackState` message is about.
    struct WatchPlaybackStateTarget: Equatable {
        let contentID: UUID
        let isEpisode: Bool
    }

    /// Resolves the target of a Watch `updatePlaybackState` message. An `episodeId` (or
    /// `contentType == "podcastEpisode"`) always means that episode, and never falls back to the phone's
    /// current audiobook. Only a message with neither an episode nor an audiobook id falls back to
    /// `currentAudiobookID` (older Watch builds).
    nonisolated static func playbackStateTarget(
        from message: [String: Any],
        currentAudiobookID: UUID?
    ) -> WatchPlaybackStateTarget? {
        let episodeIDString = message["episodeId"] as? String
        let isEpisodeMessage = episodeIDString != nil || (message["contentType"] as? String) == "podcastEpisode"
        if isEpisodeMessage {
            guard let episodeIDString, let id = UUID(uuidString: episodeIDString) else { return nil }
            return WatchPlaybackStateTarget(contentID: id, isEpisode: true)
        }
        if let idString = message["audiobookId"] as? String {
            return UUID(uuidString: idString).map { WatchPlaybackStateTarget(contentID: $0, isEpisode: false) }
        }
        return currentAudiobookID.map { WatchPlaybackStateTarget(contentID: $0, isEpisode: false) }
    }

    /// Whether a Watch playback report should stop the phone's player. The phone is paused when the
    /// Watch says it is playing and the phone is playing anything, but not for a stale report (a queued
    /// message delivered late, e.g. via background delivery, older than `maxTransportCommandAge`).
    /// `staleAge` is `staleTransportCommandAge(message)`: non-nil means the message is stale.
    nonisolated static func shouldPausePhoneForWatchPlayback(
        reportedIsPlaying: Bool?,
        phoneIsPlaying: Bool,
        staleAge: TimeInterval?
    ) -> Bool {
        guard reportedIsPlaying == true, phoneIsPlaying else { return false }
        return staleAge == nil
    }

    /// When the Watch last reported that it is playing its own copy (the report's own timestamp,
    /// Watch clock), nil once it reports that it stopped. Used to let the Watch win over a Play
    /// command it sent earlier that reaches, or finishes on, the phone late.
    private var watchLocalPlaybackSince: TimeInterval?

    /// Whether a Watch Play command was overtaken by the Watch starting its own copy: the Watch
    /// reported local playback at or after the time it sent the command. Both times are the Watch's
    /// clock. A command without a timestamp (older Watch builds) is never superseded.
    nonisolated static func isPlaySupersededByWatchPlayback(
        playSentAt: TimeInterval?,
        watchPlayingSince: TimeInterval?
    ) -> Bool {
        guard let playSentAt, let watchPlayingSince else { return false }
        return watchPlayingSince >= playSentAt
    }

    /// Runs a Watch Play command unless the Watch has since started its own copy; if the Watch
    /// takes over while the phone is still preparing, the phone is stopped again.
    private func restoreAndPlayUnlessWatchTookOver(from message: [String: Any]) async -> Bool {
        let sentAt = (message["timestamp"] as? Double) ?? (message["sentAt"] as? Double)
        if Self.isPlaySupersededByWatchPlayback(playSentAt: sentAt, watchPlayingSince: watchLocalPlaybackSince) {
            logConn.info("📱 Ignored Watch play: the Watch started its own copy after sending it")
            return false
        }
        let didPlay = await PlaybackRestorationCoordinator.shared.restoreAndPlay(from: message)
        if didPlay,
           Self.isPlaySupersededByWatchPlayback(playSentAt: sentAt, watchPlayingSince: watchLocalPlaybackSince) {
            logConn.info("📱 Stopped phone playback: the Watch started its own copy while the phone was preparing")
            AudioManager.shared.pause()
            MediaPlayerManager.shared.clearNowPlayingInfo()
            return false
        }
        return didPlay
    }

    nonisolated static let liveTransportCommands: Set<String> = ["play", "pause", "playPause", "skipForward", "skipBackward", "seek"]
    nonisolated static let maxTransportCommandAge: TimeInterval = 10

    /// Returns the command's age in seconds when it is older than `maxTransportCommandAge`
    /// (a queued command delivered late), else nil. Messages without a timestamp (older Watch
    /// builds) are never considered stale.
    nonisolated static func staleTransportCommandAge(_ message: [String: Any], now: Date = Date()) -> TimeInterval? {
        let stamp = (message["timestamp"] as? Double) ?? (message["sentAt"] as? Double)
        guard let stamp else { return nil }
        let age = now.timeIntervalSince1970 - stamp
        return age > maxTransportCommandAge ? age : nil
    }

    private func handleWatchMessage(_ message: [String: Any]) async {
        guard let action = message["action"] as? String else { return }
        
        let audioManager = AudioManager.shared
        if Self.liveTransportCommands.contains(action) {
            if let age = Self.staleTransportCommandAge(message) {
                logConn.error("📱 Dropped stale Watch command: \(action, privacy: .public) age=\(Int(age))s")
                return
            }
            logConn.info("📱 Watch command received: \(action, privacy: .public) phoneIsPlaying=\(audioManager.isPlaying)")
        }
        
        switch action {
        case "play":
            #if DEBUG
            print("📱 Watch requested play")
            #endif
            let didPlay = await self.restoreAndPlayUnlessWatchTookOver(from: message)
            if didPlay {
                NotificationCenter.default.post(name: .watchRequestedPlaybackStart, object: nil)
                self.sendPlaybackStatus(
                    isPlaying: AudioManager.shared.isPlaying,
                    includeTimingData: true,
                    cause: "watchAction"
                )
            } else {
                self.logConn.error("📱 Watch play request did not start phone playback")
            }
            
        case "pause":
            #if DEBUG
            print("📱 Watch requested pause")
            #endif
            audioManager.pause()

        case "playPause":
            #if DEBUG
            print("📱 Watch requested play/pause toggle")
            #endif
            if audioManager.isPlaying {
                audioManager.pause()
            } else {
                let didPlay = await self.restoreAndPlayUnlessWatchTookOver(from: message)
                if didPlay {
                    NotificationCenter.default.post(name: .watchRequestedPlaybackStart, object: nil)
                    self.sendPlaybackStatus(
                        isPlaying: AudioManager.shared.isPlaying,
                        includeTimingData: true,
                        cause: "watchAction"
                    )
                } else {
                    self.logConn.error("📱 Watch playPause request could not restore a playable")
                }
            }
            
        case "skipForward":
            #if DEBUG
            print("📱 Watch requested skip forward")
            #endif
            audioManager.skipForward()
            // Push new timing after skip
            sendPlaybackStatus(isPlaying: audioManager.isPlaying, includeTimingData: true, cause: "watchAction")
            
        case "skipBackward":
            #if DEBUG
            print("📱 Watch requested skip backward")
            #endif
            audioManager.skipBackward()
            // Push new timing after skip
            sendPlaybackStatus(isPlaying: audioManager.isPlaying, includeTimingData: true, cause: "watchAction")
            
        case "seek":
            if let time = message["time"] as? Double {
                #if DEBUG
                print("📱 Watch requested seek to \(time)s")
                #endif
                audioManager.seek(to: time)
                // Push new timing after seek
                sendPlaybackStatus(isPlaying: audioManager.isPlaying, includeTimingData: true, cause: "watchAction")
            }

        case "nextSegment":
            // Move to the next segment based on Core Data segments for current audiobook
            if let book = audioManager.currentAudiobook {
                if let target = self.nextSegmentStartTime(for: book, after: audioManager.currentTime) {
                    #if DEBUG
                    print("📱 Watch requested nextSegment → seeking to \(Int(target))s")
                    #endif
                    audioManager.seek(to: target)
                    sendPlaybackStatus(isPlaying: audioManager.isPlaying, includeTimingData: true, cause: "watchAction")
                } else {
                    #if DEBUG
                    print("📱 nextSegment: no next segment; ignoring")
                    #endif
                }
            }

        case "previousSegment":
            // Move to the previous segment based on Core Data segments
            if let book = audioManager.currentAudiobook {
                if let target = self.previousSegmentStartTime(for: book, before: audioManager.currentTime) {
                    #if DEBUG
                    print("📱 Watch requested previousSegment → seeking to \(Int(target))s")
                    #endif
                    audioManager.seek(to: target)
                    sendPlaybackStatus(isPlaying: audioManager.isPlaying, includeTimingData: true, cause: "watchAction")
                } else {
                    #if DEBUG
                    print("📱 previousSegment: no previous segment; seeking to 0")
                    #endif
                    audioManager.seek(to: 0)
                    sendPlaybackStatus(isPlaying: audioManager.isPlaying, includeTimingData: true, cause: "watchAction")
                }
            }

        case "nextChapter":
            // Advance to next chapter; if unavailable, use fallback chapter sizing (10m or duration/6)
            do {
                let duration = max(0, audioManager.duration)
                let current = max(0, audioManager.currentTime)
                let chunk = duration > 0 ? min(600, duration / 6) : 600
                var target = current + chunk
                if duration > 0 { target = min(target, duration) }
                #if DEBUG
                print("📱 Watch requested nextChapter → seeking to \(Int(target))s (chunk=\(Int(chunk))s)")
                #endif
                audioManager.seek(to: target)
                sendPlaybackStatus(isPlaying: audioManager.isPlaying, includeTimingData: true, cause: "watchAction")
            }

        case "previousChapter":
            // Go to previous chapter; fallback chunking when chapters unknown
            do {
                let duration = max(0, audioManager.duration)
                let current = max(0, audioManager.currentTime)
                let chunk = duration > 0 ? min(600, duration / 6) : 600
                var target = current - chunk
                if target < 0 { target = 0 }
                #if DEBUG
                print("📱 Watch requested previousChapter → seeking to \(Int(target))s (chunk=\(Int(chunk))s)")
                #endif
                audioManager.seek(to: target)
                sendPlaybackStatus(isPlaying: audioManager.isPlaying, includeTimingData: true, cause: "watchAction")
            }

        case "requestStatus":
            // Handled in reply-capable handler to avoid duplicates
            break

        case "updatePlaybackState":
            // Watch reported its local playback state (sync elapsed time back to iPhone)
            let reportedTime = message["currentTime"] as? Double
            let reportedIsPlaying = message["isPlaying"] as? Bool
            let audioManager = AudioManager.shared
            let timestamp = message["timestamp"] as? Double ?? Date().timeIntervalSince1970
            if reportedIsPlaying == true {
                watchLocalPlaybackSince = max(watchLocalPlaybackSince ?? 0, timestamp)
            } else if reportedIsPlaying == false {
                watchLocalPlaybackSince = nil
            }
            // Episode messages carry `episodeId`/`contentType` and must never be attributed to whatever
            // audiobook the phone happens to have loaded.
            let target = Self.playbackStateTarget(
                from: message,
                currentAudiobookID: audioManager.currentAudiobook?.id
            )
            if let t = reportedTime, let target {
                #if DEBUG
                print("📱 Watch reported playback state: time=\(Int(t))s, isPlaying=\(String(describing: reportedIsPlaying))")
                #endif
                // A Watch episode that has not produced a position yet reports 0; never let that
                // overwrite the phone's saved position.
                if !target.isEpisode || t > 0 {
                    let candidate = ProgressCandidate(
                        contentID: target.contentID,
                        contentType: target.isEpisode ? .podcastEpisode : .audiobook,
                        position: t,
                        positionUpdatedAt: timestamp,
                        isPlaying: reportedIsPlaying ?? false,
                        playbackMode: "local"
                    )
                    _ = applyProgressCandidate(candidate, source: "updatePlaybackState")
                }

                // If the watch is actively playing, ensure the iPhone player is paused
                // to enforce a single source of audio truth across devices. This does not depend on
                // the position being accepted: when the Watch takes over what the phone is playing,
                // the phone is ahead and its position rightly wins, yet the phone must still stop.
                if Self.shouldPausePhoneForWatchPlayback(
                    reportedIsPlaying: reportedIsPlaying,
                    phoneIsPlaying: audioManager.isPlaying,
                    staleAge: Self.staleTransportCommandAge(message)
                ) {
                    #if DEBUG
                    print("📱 Watch started local playback. Pausing iPhone player to avoid conflict.")
                    #endif
                    logConn.info("📱 Pausing iPhone: Watch reports local playback of \(target.contentID.uuidString, privacy: .public)")
                    audioManager.pause()
                    // Clear iPhone's Now Playing info to allow Watch to take control
                    MediaPlayerManager.shared.clearNowPlayingInfo()
                }

                // Don't send applicationContext back to Watch for local playback updates
                // This prevents message storms when Watch is playing locally
                #if DEBUG
                print("📱 Not sending applicationContext back for Watch local playback update")
                #endif
            } else {
                #if DEBUG
                print("📱 updatePlaybackState received without a target item or time")
                #endif
            }

        case "updatePosition":
            // Watch reported position update to ensure Core Data is single source of truth
            guard let audiobookIdString = message["audiobookId"] as? String,
                  let audiobookId = UUID(uuidString: audiobookIdString),
                  let position = message["currentTime"] as? Double else {
                #if DEBUG
                print("📱 Invalid updatePosition message: \(message)")
                #endif
                return
            }

            let timestamp = (message["positionUpdatedAt"] as? Double) ??
                (message["timestamp"] as? Double) ??
                Date().timeIntervalSince1970
            let candidate = ProgressCandidate(
                contentID: audiobookId,
                contentType: .audiobook,
                position: position,
                positionUpdatedAt: timestamp,
                isPlaying: false,
                playbackMode: "local"
            )
            if applyProgressCandidate(candidate, source: "updatePosition") {
                #if DEBUG
                print("📱 Updated Core Data position for audiobook \(audiobookIdString): \(Int(position))s")
                #endif
            }

        case "markCompleted":
            guard let audiobookIdString = message["audiobookId"] as? String,
                  let audiobookId = UUID(uuidString: audiobookIdString) else {
                #if DEBUG
                print("📱 Invalid markCompleted payload: \(message)")
                #endif
                return
            }

            let now = Date().timeIntervalSince1970
            let finishedAt = message["timestamp"] as? Double
            let context = PersistenceController.shared.viewContext
            let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
            request.fetchLimit = 1

            do {
                guard let audiobook = try context.fetch(request).first else {
                    logConn.warning("📱 markCompleted audiobook not found: \(audiobookId.uuidString)")
                    return
                }

                let lastWatchReportAt = Self.watchReportedProgressTimestamp(for: audiobookId)
                guard Self.shouldApplyWatchCompletion(
                    finishedAt: finishedAt,
                    lastWatchReportAt: lastWatchReportAt,
                    localPosition: audiobook.currentTime,
                    localTimestamp: max(
                        Self.audiobookProgressTimestamp(for: audiobookId),
                        audiobook.lastPlayedDate?.timeIntervalSince1970 ?? 0
                    ),
                    localIsActivelyPlaying: audioManager.currentAudiobook?.id == audiobookId && audioManager.isPlaying,
                    now: now
                ) else {
                    logConn.info("📱 Rejected stale Watch markCompleted for \(audiobookId.uuidString): phone listened more recently")
                    return
                }
                // Older Watch builds send no finish time: once accepted, date it at arrival as before.
                let timestamp = finishedAt ?? now
                let completionDate = Date(timeIntervalSince1970: timestamp)

                audiobook.isCompleted = true
                audiobook.currentTime = 0
                audiobook.lastPlayedDate = completionDate
                PersistenceController.shared.save()
                Self.recordAudiobookProgressTimestamp(for: audiobookId, at: timestamp)

                if audioManager.currentAudiobook?.id == audiobookId {
                    audioManager.currentTime = 0
                }

                NotificationCenter.default.post(name: .playbackHistoryDidChange, object: nil)
                refreshWatchListCachesAfterMarkPlayed()
                logConn.info("📱 Marked audiobook completed from Watch: \(audiobookId.uuidString)")
            } catch {
                logConn.error("📱 Failed to mark audiobook completed from Watch: \(error.localizedDescription)")
            }

        case "markPlayed":
            _ = await MainActor.run {
                self.handleMarkPlayedFromWatch(message)
            }

        case "removeFromQueue":
            _ = await MainActor.run {
                self.handleRemoveFromQueueFromWatch(message)
            }

        case PlaybackSpeedSync.action:
            let adopted = PlaybackSpeedSync.applyFromWatch(message["speeds"] as? [[String: Any]] ?? [])
            if let key = PlaybackSpeedSync.key(for: audioManager.currentPlayable), adopted.contains(key) {
                audioManager.reloadPlaybackRateFromStore()
            }

        case "setPlaybackRate":
            if let rate = message["rate"] as? Float {
                #if DEBUG
                print("📱 Watch requested playback rate: \(rate)x")
                #endif
                audioManager.setPlaybackRate(rate)
            }
        
        case "startSleepTimer":
            if let minutes = (message["minutes"] as? Int) ?? (message["minutes"] as? NSNumber)?.intValue {
                #if DEBUG
                print("📱 Watch requested sleep timer: \(minutes) min")
                #endif
                audioManager.startSleepTimer(minutes: minutes)
            }

        case "stopSleepTimer":
            #if DEBUG
            print("📱 Watch requested stop sleep timer")
            #endif
            audioManager.stopSleepTimer()
        
        case "requestAudioFile":
            // Watch requested an audio file for offline playback
            guard let idString = message["audiobookId"] as? String,
                  let uuid = UUID(uuidString: idString) else {
                #if DEBUG
                print("📱 Invalid or missing audiobookId in requestAudioFile message")
                #endif
                return
            }
            #if DEBUG
            print("📱 Watch requested audio file transfer for: \(idString)")
            #endif
            transferAudiobookFile(withId: uuid)

        case "requestMissingSegments":
            // Watch reports missing segments for an audiobook
            guard let idString = message["audiobookId"] as? String,
                  let uuid = UUID(uuidString: idString),
                  let missing = message["missingSegments"] as? [Int] else {
                #if DEBUG
                print("📱 Invalid requestMissingSegments payload: \(message)")
                #endif
                return
            }
            #if DEBUG
            print("📱 Watch requested missing segments for \(idString): indices=\(missing)")
            #endif
            // The watch only asks when its own validation failed, which can mean its manifest
            // is stale rather than its files missing. Clear the fingerprint so the next send
            // isn't suppressed as a duplicate — otherwise a watch stuck on an old manifest has
            // no way to obtain a correct one.
            WatchSyncCoordinator.shared.clearSegmentManifestFingerprint(for: uuid)
            WatchSyncCoordinator.shared.enqueueMissingSegments(for: uuid, segmentIndices: missing)

        case "requestSegmentTransfer":
            // Watch requested segment-based transfer for an audiobook
            guard let idString = message["audiobookId"] as? String,
                  let uuid = UUID(uuidString: idString) else {
                #if DEBUG
                print("📱 Invalid or missing audiobookId in requestSegmentTransfer message")
                #endif
                return
            }
            #if DEBUG
            print("📱 Watch requested segment transfer for: \(idString)")
            #endif
            // As above: re-send the manifest even if unchanged, so a watch whose stored
            // manifest has drifted can recover without re-transferring the whole book.
            WatchSyncCoordinator.shared.clearSegmentManifestFingerprint(for: uuid)
            transferAudiobookFile(withId: uuid)

        case "createBookmark":
            guard let idString = message["audiobookId"] as? String,
                  let uuid = UUID(uuidString: idString),
                  let title = message["title"] as? String,
                  let position = message["position"] as? Double else {
                #if DEBUG
                print("📱 Invalid createBookmark payload: \(message)")
                #endif
                return
            }
            let note = (message["note"] as? String) ?? ""
            let createdTs = (message["createdDate"] as? Double) ?? Date().timeIntervalSince1970
            createBookmark(for: uuid, title: title, note: note, position: position, createdDate: Date(timeIntervalSince1970: createdTs))

        case "fileReceivedConfirmation":
            guard let idString = message["audiobookId"] as? String,
                  let uuid = UUID(uuidString: idString),
                  let fileSize = parseInt64Value(message["fileSize"]) else {
                #if DEBUG
                print("📱 Invalid fileReceivedConfirmation payload: \(message)")
                #endif
                return
            }
            let segmentIndex: Int? = {
                if let n = message["segmentIndex"] as? NSNumber { return n.intValue }
                if let i = message["segmentIndex"] as? Int { return i }
                return nil
            }()
            let availableStorageBytes = parseInt64Value(message["availableStorageBytes"])
            let totalStorageBytes = parseInt64Value(message["totalStorageBytes"])
            #if DEBUG
            print("📱 ✅ WATCH CONFIRMATION: Watch successfully received file for audiobook \(idString) (\(fileSize) bytes) seg=\(segmentIndex.map(String.init) ?? "-")")
            #endif
            logConn.info("✅ WATCH CONFIRMATION: File receipt confirmed by watch - audiobookId=\(idString) size=\(fileSize)")
            // Forward to WatchSyncCoordinator for final validation
            WatchSyncCoordinator.shared.handleWatchFileConfirmation(
                audiobookId: uuid,
                fileSize: fileSize,
                segmentIndex: segmentIndex,
                availableStorageBytes: availableStorageBytes,
                totalStorageBytes: totalStorageBytes
            )

        case "fileReceiveError":
            guard let idString = message["audiobookId"] as? String,
                  let uuid = UUID(uuidString: idString),
                  let error = message["error"] as? String else {
                #if DEBUG
                print("📱 Invalid fileReceiveError payload: \(message)")
                #endif
                return
            }
            let failureReason = message["failureReason"] as? String
            let errorCode = message["errorCode"] as? Int
            let segmentIndex = message["segmentIndex"] as? Int
            let availableStorageBytes = parseInt64Value(message["availableStorageBytes"])
            let totalStorageBytes = parseInt64Value(message["totalStorageBytes"])
            #if DEBUG
            print("📱 ❌ WATCH ERROR: Watch failed to receive file for audiobook \(idString): \(error)")
            #endif
            logConn.error("❌ WATCH ERROR: File receive failed on watch - audiobookId=\(idString) error=\(error)")
            WatchSyncCoordinator.shared.handleWatchFileError(
                audiobookId: uuid,
                error: error,
                failureReason: failureReason,
                errorCode: errorCode,
                segmentIndex: segmentIndex,
                availableStorageBytes: availableStorageBytes,
                totalStorageBytes: totalStorageBytes
            )

        case "clearSyncQueue":
            guard let cancelledTransfers = message["cancelledTransfers"] as? Int else {
                #if DEBUG
                print("📱 Invalid clearSyncQueue payload: \(message)")
                #endif
                return
            }
            #if DEBUG
            print("📱 🧹 WATCH REQUEST: Clear sync queue (watch cancelled \(cancelledTransfers) transfers)")
            #endif
            logConn.info("🧹 WATCH REQUEST: Clear sync queue - watch cancelled \(cancelledTransfers) transfers")

            // Clear the iPhone's sync queue
            WatchSyncCoordinator.shared.clearQueue()

        // MARK: Episode Sync Messages

        case "episodeReceivedConfirmation":
            guard let idString = message["episodeId"] as? String,
                  let uuid = UUID(uuidString: idString),
                  let fileSize = parseInt64Value(message["fileSize"]) else {
                #if DEBUG
                print("📱 Invalid episodeReceivedConfirmation payload: \(message)")
                #endif
                return
            }
            let availableStorageBytes = parseInt64Value(message["availableStorageBytes"])
            let totalStorageBytes = parseInt64Value(message["totalStorageBytes"])
            #if DEBUG
            print("📱 ✅ WATCH EPISODE CONFIRMATION: Watch received episode \(idString) (\(fileSize) bytes)")
            #endif
            logConn.info("✅ WATCH EPISODE CONFIRMATION: episodeId=\(idString) size=\(fileSize)")
            WatchSyncCoordinator.shared.handleWatchEpisodeConfirmation(
                episodeId: uuid,
                fileSize: fileSize,
                availableStorageBytes: availableStorageBytes,
                totalStorageBytes: totalStorageBytes
            )

        case "episodeReceiveError":
            guard let idString = message["episodeId"] as? String,
                  let uuid = UUID(uuidString: idString),
                  let error = message["error"] as? String else {
                #if DEBUG
                print("📱 Invalid episodeReceiveError payload: \(message)")
                #endif
                return
            }
            let failureReason = message["failureReason"] as? String
            let errorCode = message["errorCode"] as? Int
            let availableStorageBytes = parseInt64Value(message["availableStorageBytes"])
            let totalStorageBytes = parseInt64Value(message["totalStorageBytes"])
            #if DEBUG
            print("📱 ❌ WATCH EPISODE ERROR: Episode \(idString) receive failed: \(error)")
            #endif
            logConn.error("❌ WATCH EPISODE ERROR: episodeId=\(idString) error=\(error)")
            WatchSyncCoordinator.shared.handleWatchEpisodeError(
                episodeId: uuid,
                error: error,
                failureReason: failureReason,
                errorCode: errorCode,
                availableStorageBytes: availableStorageBytes,
                totalStorageBytes: totalStorageBytes
            )

        case "fileEvicted":
            guard let idString = message["audiobookId"] as? String,
                  let uuid = UUID(uuidString: idString) else {
                #if DEBUG
                print("📱 Invalid fileEvicted payload: \(message)")
                #endif
                return
            }
            let segmentIndex = message["segmentIndex"] as? Int
            #if DEBUG
            print("📱 🧹 WATCH EVICTION: Watch evicted audiobook file \(idString) segment=\(segmentIndex.map(String.init) ?? "nil")")
            #endif
            logConn.warning("🧹 WATCH EVICTION: audiobookId=\(idString) segment=\(segmentIndex.map(String.init) ?? "nil")")
            WatchSyncCoordinator.shared.handleWatchFileEvicted(audiobookId: uuid, segmentIndex: segmentIndex)

        case "episodeEvicted":
            guard let idString = message["episodeId"] as? String,
                  let uuid = UUID(uuidString: idString) else {
                #if DEBUG
                print("📱 Invalid episodeEvicted payload: \(message)")
                #endif
                return
            }
            #if DEBUG
            print("📱 🧹 WATCH EPISODE EVICTION: Watch evicted episode \(idString)")
            #endif
            logConn.warning("🧹 WATCH EPISODE EVICTION: episodeId=\(idString)")
            WatchSyncCoordinator.shared.handleWatchEpisodeEvicted(episodeId: uuid)

        case "episodePlayed":
            guard let idString = message["episodeId"] as? String,
                  let uuid = UUID(uuidString: idString) else {
                #if DEBUG
                print("📱 Invalid episodePlayed payload: \(message)")
                #endif
                return
            }
            let currentTime = message["currentTime"] as? Double ?? 0.0
            let now = Date().timeIntervalSince1970
            let finishedAt = message["timestamp"] as? Double
            let timestamp = finishedAt ?? now

            #if DEBUG
            print("📱 ▶️ WATCH EPISODE PLAYED: episodeId=\(idString) currentTime=\(currentTime)")
            #endif
            logConn.info("▶️ WATCH EPISODE PLAYED: episodeId=\(idString) currentTime=\(currentTime)")

            let context = PersistenceController.shared.viewContext
            let request = NSFetchRequest<Episode>(entityName: "Episode")
            request.predicate = NSPredicate(format: "id == %@", uuid as CVarArg)
            request.fetchLimit = 1
            do {
                if let episode = try context.fetch(request).first {
                    let isActivelyPlayingThis = (audioManager.currentPlayable as? Episode)?.id == uuid && audioManager.isPlaying
                    guard Self.shouldApplyWatchCompletion(
                        finishedAt: finishedAt,
                        lastWatchReportAt: Self.watchReportedProgressTimestamp(for: uuid),
                        localPosition: episode.currentTime,
                        localTimestamp: max(
                            Self.episodeProgressTimestamp(for: uuid),
                            episode.playedDate?.timeIntervalSince1970 ?? 0
                        ),
                        localIsActivelyPlaying: isActivelyPlayingThis,
                        now: now
                    ) else {
                        logConn.info("▶️ Rejected stale Watch episodePlayed for \(idString): phone listened more recently")
                        return
                    }
                    episode.isPlayed = true
                    episode.isNew = false
                    episode.playedDate = Date(timeIntervalSince1970: timestamp)
                    episode.currentTime = currentTime
                    try context.save()
                    Self.recordEpisodeProgressTimestamp(for: uuid, at: timestamp)
                    SmartPlaylistInvalidationCenter.notifyFromAnyThread(.episodePlaybackCompleted)
                    NotificationCenter.default.post(name: .playbackHistoryDidChange, object: nil)
                    refreshWatchListCachesAfterMarkPlayed()
                }
            } catch {
                logConn.error("❌ Failed to update episode played state: \(error.localizedDescription)")
            }

        case "updateEpisodePosition":
            guard let idString = message["episodeId"] as? String,
                  let uuid = UUID(uuidString: idString) else {
                #if DEBUG
                print("📱 Invalid updateEpisodePosition payload: \(message)")
                #endif
                return
            }
            let currentTime = message["currentTime"] as? Double ?? 0.0
            let timestamp = (message["positionUpdatedAt"] as? Double) ??
                (message["timestamp"] as? Double) ??
                Date().timeIntervalSince1970

            #if DEBUG
            print("📱 ⏱️ WATCH EPISODE POSITION: episodeId=\(idString) currentTime=\(currentTime)")
            #endif
            logConn.info("⏱️ WATCH EPISODE POSITION: episodeId=\(idString) currentTime=\(currentTime)")
            let candidate = ProgressCandidate(
                contentID: uuid,
                contentType: .podcastEpisode,
                position: currentTime,
                positionUpdatedAt: timestamp,
                isPlaying: false,
                playbackMode: "local"
            )
            _ = applyProgressCandidate(candidate, source: "updateEpisodePosition")

        case "removeEpisodeFromWatch":
            guard let idString = message["episodeId"] as? String,
                  let uuid = UUID(uuidString: idString) else {
                #if DEBUG
                print("📱 Invalid removeEpisodeFromWatch payload: \(message)")
                #endif
                return
            }
            let timestamp = message["timestamp"] as? Double ?? Date().timeIntervalSince1970
            logConn.info("🗑️ WATCH EPISODE REMOVE: episodeId=\(idString)")
            WatchSyncCoordinator.shared.handleWatchEpisodeRemoval(
                episodeId: uuid,
                requestedAt: Date(timeIntervalSince1970: timestamp)
            )

        case "submitDiagnosticLogSnapshot":
            guard let logText = message["logText"] as? String, !logText.isEmpty else {
                logConn.error("❌ Watch diagnostic snapshot missing log text")
                return
            }
            let deviceName = (message["device"] as? String) ?? "watch"
            DiagnosticLogStore.shared.storeCompanionSnapshot(deviceName: deviceName, text: logText)
            RemoteLogs.relayWatchSnapshot(logText, reply: message)
            logConn.info("📥 Stored diagnostic snapshot from \(deviceName)")

        default:
            #if DEBUG
            print("📱 Unknown action from Watch: \(action)")
            #endif
        }
    }

    // MARK: - Segment navigation helpers (iPhone)
    private func fetchSegments(for audiobook: Audiobook) -> [NSManagedObject] {
        let context = PersistenceController.shared.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "audiobook == %@", audiobook)
        // Prefer startTime when present, otherwise segmentIndex
        let sort1 = NSSortDescriptor(key: "startTime", ascending: true)
        let sort2 = NSSortDescriptor(key: "segmentIndex", ascending: true)
        request.sortDescriptors = [sort1, sort2]
        let segments = (try? context.fetch(request)) ?? []
        return segments
    }

    private func nextSegmentStartTime(for audiobook: Audiobook, after time: Double) -> Double? {
        let segments = fetchSegments(for: audiobook)
        guard !segments.isEmpty else {
            return audiobook.sortedSourceParts.map(\.startTime).first(where: { $0 > time })
        }
        // If startTime missing or zero for all, approximate using segmentIndex and uniform duration
        let hasStartTimes = segments.contains { ($0.value(forKey: "startTime") as? Double ?? 0) > 0 }
        if hasStartTimes {
            return segments.compactMap { $0.value(forKey: "startTime") as? Double }.first(where: { $0 > time })
        } else {
            // Approximate using segmentIndex and average duration
            let durations = segments.compactMap { $0.value(forKey: "duration") as? Double }.filter { $0 > 0 }
            let avg = durations.isEmpty ? max(600, audiobook.duration / 6) : (durations.reduce(0, +) / Double(durations.count))
            // Find current index approx
            let idxs: [Int] = segments.compactMap { ($0.value(forKey: "segmentIndex") as? Int32).map(Int.init) }
            guard let maxIdx = idxs.max() else { return nil }
            let approxIndex = min(max(Int(time / max(avg, 1)), 0), maxIdx)
            let nextIndex = min(approxIndex + 1, maxIdx)
            return Double(nextIndex) * avg
        }
    }

    private func previousSegmentStartTime(for audiobook: Audiobook, before time: Double) -> Double? {
        let segments = fetchSegments(for: audiobook)
        guard !segments.isEmpty else {
            return audiobook.sortedSourceParts.map(\.startTime).last(where: { $0 < time }) ?? 0
        }
        let hasStartTimes = segments.contains { ($0.value(forKey: "startTime") as? Double ?? 0) > 0 }
        if hasStartTimes {
            let starts = segments.compactMap { $0.value(forKey: "startTime") as? Double }
            return starts.last(where: { $0 < time }) ?? 0
        } else {
            let durations = segments.compactMap { $0.value(forKey: "duration") as? Double }.filter { $0 > 0 }
            let avg = durations.isEmpty ? max(600, audiobook.duration / 6) : (durations.reduce(0, +) / Double(durations.count))
            let approxIndex = max(Int(time / max(avg, 1)) - 1, 0)
            return Double(approxIndex) * avg
        }
    }

    /// Get cached serialized data or perform fresh serialization
    private func getCachedSerializedData(for audiobook: Audiobook) async -> SerializedAudiobookData {
        let audiobookId = audiobook.id?.uuidString ?? ""

        // Check cache
        if let cached = serializationCache[audiobookId], !cached.isStale() {
            return cached
        }

        // Perform serialization — serializeChapters is async (AVFoundation metadata read)
        let chapters = await serializeChapters(for: audiobook)
        let segments = serializeSegments(for: audiobook)
        let bookmarks = serializeBookmarks(for: audiobook)

        let data = SerializedAudiobookData(
            chapters: chapters,
            segments: segments,
            bookmarks: bookmarks,
            timestamp: Date().timeIntervalSince1970
        )

        // Cache it
        serializationCache[audiobookId] = data
        return data
    }

    /// Invalidate cache when audiobook data changes (call from createBookmark, etc.)
    private func invalidateSerializationCache(for audiobook: Audiobook) {
        let audiobookId = audiobook.id?.uuidString ?? ""
        serializationCache.removeValue(forKey: audiobookId)
    }

    private func refreshAudiobookBookmarkMetadata(for audiobookIDs: Set<UUID>, reason: String) {
        guard !audiobookIDs.isEmpty else { return }

        let context = PersistenceController.shared.container.viewContext
        for audiobookID in audiobookIDs {
            let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "id == %@", audiobookID as CVarArg)

            do {
                if let audiobook = try context.fetch(request).first {
                    refreshAudiobookBookmarkMetadata(for: audiobook, reason: reason)
                }
            } catch {
                logConn.error("Failed to refresh bookmark metadata for \(audiobookID.uuidString): \(error.localizedDescription)")
            }
        }
    }

    private func refreshAudiobookBookmarkMetadata(for audiobook: Audiobook, reason: String) {
        invalidateSerializationCache(for: audiobook)
        logConn.info("Refreshing audiobook bookmark metadata: \(audiobook.title ?? "Unknown", privacy: .public), reason=\(reason, privacy: .public)")
        sendAudiobookToWatch(audiobook)
    }

    private func serializeBookmarks(for audiobook: Audiobook) -> [[String: Any]] {
        let context = PersistenceController.shared.container.viewContext
        let request = NSFetchRequest<NSManagedObject>(entityName: "Bookmark")
        // Exclude the hidden auto-bookmark safety net (note == sentinel); it is a per-device
        // recovery aid, not a user-created bookmark, and must not clutter the Watch's list.
        request.predicate = NSPredicate(
            format: "audiobook == %@ AND (note == nil OR note != %@)",
            audiobook, PlayerViewModel.autoBookmarkNoteSentinel
        )
        request.sortDescriptors = [NSSortDescriptor(key: "position", ascending: true)]
        do {
            let results = try context.fetch(request)
            return results.map { bm in
                let id = bm.value(forKey: "id") as? UUID ?? UUID()
                let title = bm.value(forKey: "title") as? String ?? ""
                let note = bm.value(forKey: "note") as? String ?? ""
                let position = bm.value(forKey: "position") as? Double ?? 0
                let created = bm.value(forKey: "createdDate") as? Date ?? Date()
                return [
                    "id": id.uuidString,
                    "title": title,
                    "note": note,
                    "position": position,
                    "createdDate": created.timeIntervalSince1970
                ]
            }
        } catch {
            #if DEBUG
            print("📱 Failed to serialize bookmarks: \(error.localizedDescription)")
            #endif
            return []
        }
    }

    private func serializeSegments(for audiobook: Audiobook) -> [[String: Any]] {
        let context = PersistenceController.shared.container.viewContext
        let request = NSFetchRequest<AudiobookSegment>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(format: "audiobook == %@", audiobook)
        request.sortDescriptors = [
            NSSortDescriptor(key: "startTime", ascending: true),
            NSSortDescriptor(key: "segmentIndex", ascending: true)
        ]

        do {
            let results = try context.fetch(request)
            #if DEBUG
            print("📱 Serializing \(results.count) segments for \(audiobook.title ?? "Unknown")")
            #endif
            return results.map { segment in
                let id = segment.id ?? UUID()
                let segmentIndex = segment.segmentIndex
                let trimmedChapterTitle = segment.chapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                let storedTitle = segment.title ?? ""
                let startTime = segment.startTime
                let duration = segment.duration
                let fileSize = segment.fileSize
                let isChapterBased = segment.isChapterBased
                let chapterTitle = segment.chapterTitle ?? ""

                // Determine final title - prefer chapter title if chapter-based
                let finalTitle: String
                if isChapterBased && !(trimmedChapterTitle?.isEmpty ?? true) {
                    finalTitle = trimmedChapterTitle!
                } else {
                    finalTitle = storedTitle
                }

                var serializedSegment: [String: Any] = [
                    "id": id.uuidString,
                    "segmentIndex": Int(segmentIndex),
                    "title": finalTitle,
                    "startTime": startTime,
                    "duration": duration,
                    "fileSize": fileSize,
                    "isChapterBased": isChapterBased,
                    "chapterTitle": chapterTitle
                ]
                if let checksum = checksumForSerializedSegment(segment) {
                    serializedSegment["checksum"] = checksum
                }
                return serializedSegment
            }
        } catch {
            #if DEBUG
            print("📱 Failed to serialize segments: \(error.localizedDescription)")
            #endif
            return []
        }
    }

    private func checksumForSerializedSegment(_ segment: AudiobookSegment) -> String? {
        guard let segmentId = segment.id else { return nil }

        let url: URL?
        if let relativePath = segment.fileRelativePath, !relativePath.isEmpty {
            url = StorageService.shared.resolveSegmentPath(relativePath)
        } else if let fileURL = segment.fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
            url = fileURL
        } else {
            url = nil
        }

        guard let url else { return nil }

        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? segment.fileSize
        let modificationTime = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = segmentId.uuidString

        if let cached = segmentChecksumCache[cacheKey],
           cached.fileSize == fileSize,
           cached.modificationTime == modificationTime {
            return cached.checksum
        }

        guard let checksum = ChecksumHelper.sha256Hex(of: url) else { return nil }
        segmentChecksumCache[cacheKey] = CachedSegmentChecksum(
            fileSize: fileSize,
            modificationTime: modificationTime,
            checksum: checksum
        )
        return checksum
    }

    private func createBookmark(for audiobookId: UUID, title: String, note: String, position: Double, createdDate: Date) {
        let context = PersistenceController.shared.container.viewContext
        let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        request.fetchLimit = 1
        request.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
        do {
            guard let book = try context.fetch(request).first else {
                #if DEBUG
                print("📱 Audiobook not found for bookmark add: \(audiobookId)")
                #endif
                return
            }
            // Create managed object without generated class dependency
            guard let entity = NSEntityDescription.entity(forEntityName: "Bookmark", in: context) else { return }
            let bm = NSManagedObject(entity: entity, insertInto: context)
            bm.setValue(UUID(), forKey: "id")
            bm.setValue(title, forKey: "title")
            bm.setValue(note, forKey: "note")
            bm.setValue(position, forKey: "position")
            bm.setValue(createdDate, forKey: "createdDate")
            bm.setValue(book, forKey: "audiobook")

            try context.save()
            #if DEBUG
            print("📱 Created bookmark at \(position)s: \(title)")
            #endif

            refreshAudiobookBookmarkMetadata(for: book, reason: "watchCreateBookmark")
        } catch {
            #if DEBUG
            print("📱 Failed to create bookmark: \(error.localizedDescription)")
            #endif
        }
    }
    
    private func transferAudiobookFile(withId id: UUID) {
        // Delegate file transfer to WatchSyncCoordinator
        let context = PersistenceController.shared.container.viewContext
        let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        request.fetchLimit = 1
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        
        do {
            if let audiobook = try context.fetch(request).first {
                #if DEBUG
                print("📱 Delegating file transfer to WatchSyncCoordinator for: \(audiobook.title ?? "Unknown")")
                #endif
                logConn.info("Delegating file transfer to WatchSyncCoordinator")
                WatchSyncCoordinator.shared.enqueueTransfer(for: audiobook)
            } else {
                #if DEBUG
                print("📱 Audiobook not found for id: \(id)")
                #endif
                logConn.error("Audiobook not found for transfer request: \(id)")
            }
        } catch {
            #if DEBUG
            print("📱 Failed to fetch audiobook for transfer: \(error.localizedDescription)")
            #endif
            logConn.error("Failed to fetch audiobook for transfer: \(error.localizedDescription)")
        }
    }
    
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String : Any]) {
        DispatchQueue.main.async {
            #if DEBUG
            print("📱 Received user info from Watch: \(userInfo)")
            #endif
            self.logConn.info("Received user info from Watch")
            // Process userInfo payloads through the same action router as sendMessage payloads.
            Task { await self.handleWatchMessage(userInfo) }
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        DispatchQueue.main.async {
            let metadata = fileTransfer.file.metadata ?? [:]
            let audiobookTitle = metadata["title"] as? String ?? "Unknown"
            let fileSize = (metadata["fileSize"] as? NSNumber)?.int64Value ?? -1
            
            #if targetEnvironment(simulator)
            let deviceType = "SIMULATOR"
            #else
            let deviceType = "DEVICE"
            #endif
            
            if let error = error {
                self.logConn.error("📱❌ [didFinish] File transfer FAILED on \(deviceType): \(error.localizedDescription)")
                self.logConn.error("📱📋 [didFinish] Transfer details - title: \(audiobookTitle), size: \(fileSize) bytes")
            } else {
                self.logConn.info("📱✅ [didFinish] File transfer COMPLETED on \(deviceType): \(audiobookTitle)")
                self.logConn.info("📱📋 [didFinish] Transfer details - size: \(fileSize) bytes, metadata: \(metadata)")
                
                #if targetEnvironment(simulator)
                self.logConn.warning("📱⚠️ [didFinish] SIMULATOR LIMITATION: This success only means file was QUEUED, not delivered to Watch")
                self.logConn.warning("📱⚠️ [didFinish] The Watch simulator will NEVER receive this file - test on physical devices")
                #endif
                
                // Log outstanding transfers for debugging
                let outstanding = session.outstandingFileTransfers.count
                if outstanding > 0 {
                    self.logConn.info("📱🔎 [didFinish] Outstanding file transfers remaining: \(outstanding)")
                } else {
                    self.logConn.info("📱🔎 [didFinish] No outstanding file transfers")
                }
            }
            
            // Forward to WatchSyncCoordinator
            WatchSyncCoordinator.shared.handleFileTransferCompletion(transfer: fileTransfer, error: error)
        }
    }
    
    private func updateConnectionStatus() {
        guard let session = session else {
            isWatchAppInstalled = false
            isWatchReachable = false
            watchState = .notSupported
            logConn.warning("📱 Watch session is nil - connectivity not supported")
            return
        }
        
        let wasWatchAppInstalled = isWatchAppInstalled
        let wasReachable = isWatchReachable
        let oldState = watchState
        isWatchAppInstalled = session.isWatchAppInstalled
        isWatchReachable = session.isReachable
        
        // Update watch state based on session status
        if !WCSession.isSupported() {
            watchState = .notSupported
        } else if session.activationState != .activated {
            watchState = .notActivated
        } else if !session.isWatchAppInstalled {
            watchState = .appNotInstalled
        } else if !session.isReachable {
            watchState = .notReachable
        } else {
            watchState = .ready
        }
        
        logConn.debug("Watch status installed=\(self.isWatchAppInstalled) reachable=\(self.isWatchReachable) state=\(String(describing: self.watchState))")
        
        // Log state transitions for debugging
        if oldState != watchState {
            logConn.info("📱 Watch state changed: \(String(describing: oldState)) → \(String(describing: self.watchState))")
            
            switch watchState {
            case .notReachable:
                // This is normal - watch may be asleep, out of range, or airplane mode
                logConn.info("📱 ℹ️ Watch not reachable (normal if watch is asleep, out of range, or in airplane mode)")
            case .appNotInstalled:
                logConn.warning("📱 ⚠️ Watch app not installed - sync features unavailable")
            case .ready:
                logConn.info("📱 ✅ Watch ready for sync operations")
            case .notSupported:
                logConn.error("📱 ❌ Watch connectivity not supported on this device")
            case .notActivated:
                logConn.warning("📱 ⚠️ Watch session not activated - attempting to activate")
                // Try to reactivate
                session.activate()
            }
        }
        
        // Send initial sync as soon as Watch becomes ready (with cooldown to prevent
        // redundant re-sends during BLE flaps)
        if !wasReachable && isWatchReachable && watchState.canSync {
            let now = Date().timeIntervalSince1970
            let timeSinceLastInitialSync = now - lastInitialSyncSentAt
            if timeSinceLastInitialSync >= initialSyncCooldown {
                lastInitialSyncSentAt = now
                logConn.info("📱 Watch became reachable - sending initial sync (last sent \(Int(timeSinceLastInitialSync))s ago)")
                sendInitialSync()
            } else {
                logConn.info("📱 Watch became reachable - skipping initial sync (sent \(Int(timeSinceLastInitialSync))s ago, cooldown \(Int(initialSyncCooldown))s)")
                // Still send a tick so the Watch gets fresh playback state
                sendTick(force: true)
            }
        }

        if !wasWatchAppInstalled && isWatchAppInstalled {
            WatchSyncCoordinator.shared.handleWatchAppInstallationChanged(isInstalled: true)
        }
        
        // Handle reachability loss gracefully
        if wasReachable && !isWatchReachable {
            logConn.info("📱 Watch became unreachable - sync will resume when connection is restored")
        }
    }
    
    private func sendInitialSync() {
        // Early exit if Watch app not installed
        guard let session = session, session.isWatchAppInstalled else { return }

        #if DEBUG
        print("📱 Sending initial sync to Watch...")
        #endif
        let audioManager = AudioManager.shared

        // Build authoritative library payload (continue listening + on deck) for pruning
        invalidateContinueListeningCache()
        invalidateOnDeckCache()
        let libraryPayload = authoritativeLibraryPayload()

        // Send one consolidated context with authoritative library included.
        // Previously sent authoritative library separately, but it got overwritten by
        // the subsequent application context update.
        if audioManager.currentAudiobook != nil {
            var context = buildContext(includeTiming: true, includeAudiobook: true)
            context.merge(libraryPayload) { _, new in new }
            pushApplicationContext(
                includeTiming: true,
                throttleSeconds: 0,
                includeAudiobook: true,
                context: context
            )
        } else {
            // No active audiobook metadata to send; build tick context with library included.
            var tickContext = buildPlaybackTickPayload()
            tickContext.merge(libraryPayload) { _, new in new }
            pushApplicationContextWithThrottle(context: tickContext, throttleSeconds: 0)
        }

        // Also send authoritative library via the change-event lane so the Watch can
        // process it through processChangeMessage and run pruneStaleLocalFiles().
        // The application context above embeds the library data but processLegacyMessage
        // does not extract it for pruning — only processChangeMessage does.
        sendAuthoritativeLibraryList()
    }
    
    private func pushApplicationContextWithThrottle(context: [String: Any], throttleSeconds: TimeInterval) {
        guard let session = session, session.isWatchAppInstalled else { return }
        
        do {
            try session.updateApplicationContext(context)
            logConn.info("📱 Sent playback tick with authoritative library (~\(estimatePayloadSize(context)) bytes)")
        } catch {
            logConn.error("Failed to send playback tick: \(error.localizedDescription)")
        }
    }
    
    private func buildPlaybackTickPayload() -> [String: Any] {
        let audioManager = AudioManager.shared
        let currentState = TickState(
            isPlaying: audioManager.isPlaying,
            playbackRate: audioManager.playbackRate,
            currentTime: audioManager.currentTime,
            duration: audioManager.duration,
            chapterIndex: getCurrentChapterIndex(for: audioManager.currentTime, audiobook: audioManager.currentAudiobook)
        )
        
        var payload: [String: Any] = [
            "lane": SyncLane.playbackTick.rawValue,
            "seq": nextLaneSeq(.playbackTick),
            "epoch": sessionEpoch,
            "sentAt": Date().timeIntervalSince1970,
            "isPlaying": currentState.isPlaying,
            "playbackRate": currentState.playbackRate,
            "currentTime": currentState.currentTime,
            "duration": currentState.duration,
            "skipForwardInterval": audioManager.skipForwardInterval,
            "skipBackwardInterval": audioManager.skipBackwardInterval,
            "watchMaxSyncSpaceMB": AppPreferences.watchMaxSyncSpaceMB(),
            "resumeRewindEnabled": AppPreferences.resumeRewindEnabled(),
            "resumeRewindThreshold": AppPreferences.resumeRewindThreshold(),
            "resumeRewindAmount": AppPreferences.resumeRewindAmount()
        ]
        
        if let chapterIndex = currentState.chapterIndex {
            payload["currentChapterIndex"] = chapterIndex
        }
        appendCurrentContentMetadata(into: &payload, audioManager: audioManager)
        
        return payload
    }

    /// Sends the authoritative Continue Listening + On Deck list to Watch.
    /// Watch uses this to prune local files no longer on either list.
    /// Called on connect and whenever the library changes.
    func sendAuthoritativeLibraryList() {
        guard let session = session, session.isWatchAppInstalled else { return }
        invalidateContinueListeningCache()
        invalidateOnDeckCache()
        invalidatePlaylistsCache()
        let payload = authoritativeLibraryPayload()
        var message: [String: Any] = [
            "action": "authoritativeLibrary",
            "lane": SyncLane.changeEvent.rawValue
        ]
        message.merge(payload) { _, new in new }
        logConn.info("📱 Sending authoritative library list to Watch")
        // Delivered only via transferUserInfo. The application context is a single
        // latest-state-wins slot that must keep holding *playback* state: pushing this
        // ~67 KB library payload there replaced the playback tick, so a Watch opened
        // later saw the library but not what was playing (logs 2026-10-31). The
        // userInfo queue is FIFO, survives being superseded, is delivered even when
        // the Watch is unreachable, and the Watch's didReceiveUserInfo routes it
        // through the same changeEvent handler.
        watchSyncQueue.async { [weak self] in
            guard let self = self else { return }
            let transfer = session.transferUserInfo(message)
            DispatchQueue.main.async {
                self.logConn.info("📬 Queued authoritative library userInfo to Watch (id=\(transfer.hash))")
            }
        }
        PlaybackSpeedSync.sendToWatch()
    }

    func pushWatchPreferencesToWatch() {
        guard FeatureFlags.watchSyncEnabled else { return }
        let context = buildContext(includeTiming: false, includeAudiobook: false)
        pushApplicationContext(
            includeTiming: false,
            throttleSeconds: 0,
            includeAudiobook: false,
            context: context
        )
        logConn.info("📱 Pushed watch preference context update")
    }

    // MARK: - Application Context
    private func buildContext(includeTiming: Bool, includeAudiobook: Bool) -> [String: Any] {
        let audioManager = AudioManager.shared
        var context: [String: Any] = [
            "action": "playbackStatus",
            "isPlaying": audioManager.isPlaying,
            "playbackRate": audioManager.playbackRate,
            "accentColor": currentAccentColorRawValue(),
            "skipForwardInterval": audioManager.skipForwardInterval,
            "skipBackwardInterval": audioManager.skipBackwardInterval,
            "watchMaxSyncSpaceMB": AppPreferences.watchMaxSyncSpaceMB(),
            "resumeRewindEnabled": AppPreferences.resumeRewindEnabled(),
            "resumeRewindThreshold": AppPreferences.resumeRewindThreshold(),
            "resumeRewindAmount": AppPreferences.resumeRewindAmount(),
            "sleepTimerActive": audioManager.sleepTimerActive,
            "sleepTimerRemaining": audioManager.sleepTimerRemaining,
            "sentAt": Date().timeIntervalSince1970,
            "seq": nextSeq(),
            "epoch": sessionEpoch
        ]
        appendCurrentContentMetadata(into: &context, audioManager: audioManager)
        if includeTiming {
            context["currentTime"] = audioManager.currentTime
            context["duration"] = audioManager.duration
            context["progress"] = audioManager.duration > 0 ? audioManager.currentTime / audioManager.duration : 0
            
            // Include current chapter index for Watch chapter navigation sync
            if let chapterIndex = getCurrentChapterIndex(for: audioManager.currentTime, audiobook: audioManager.currentAudiobook) {
                context["currentChapterIndex"] = chapterIndex
            }
        }
        if includeAudiobook, let audiobook = audioManager.currentAudiobook {
            // Use already-cached chapter data; full chapter loading happens via sendSnapshot (async)
            let audiobookId = audiobook.id?.uuidString ?? UUID().uuidString
            let cachedChapters = serializationCache[audiobookId]?.chapters ?? []
            let audiobookData: [String: Any] = [
                "id": audiobookId,
                "title": audiobook.title ?? "",
                "author": audiobook.author ?? "",
                "duration": audiobook.duration,
                "isCompleted": audiobook.isCompleted,
                "lastPlayedDate": audiobook.lastPlayedDate?.timeIntervalSince1970 ?? 0,
                "dateAdded": audiobook.dateAdded?.timeIntervalSince1970 ?? 0,
                "chapters": cachedChapters,
                "bookmarks": serializeBookmarks(for: audiobook),
                "segments": serializeSegments(for: audiobook),
                "artwork": artworkBase64(for: audiobook)
            ]
            context["audiobook"] = audiobookData
        }
        return context
    }

    private func currentAccentColorRawValue(defaults: UserDefaults = .standard) -> String {
        if let stored = defaults.string(forKey: AppPreferenceKey.accentColor),
           AccentColorOption(rawValue: stored) != nil {
            return stored
        }
        return AccentColorOption.default.rawValue
    }

    private func pushApplicationContext(includeTiming: Bool, throttleSeconds: TimeInterval = 0, includeAudiobook: Bool = true, context: [String: Any]? = nil) {
        guard let session = session else { 
            #if DEBUG
            print("📱 Cannot push application context - session is nil")
            #endif
            return 
        }
        
        guard session.activationState == .activated else {
            #if DEBUG
            print("📱 Cannot push application context - session not activated (state: \(session.activationState.rawValue))")
            #endif
            return
        }

        guard session.isWatchAppInstalled else {
            #if DEBUG
            print("📱 Cannot push application context - Watch app not installed")
            #endif
            return
        }
        
        // CRITICAL FIX: Use watch state to prevent UI freezes
        guard watchState.canSync else {
            // DIAGNOSTIC: Log when sync is blocked to identify root cause
            #if DEBUG
            print("📱 BLOCKING SYNC: watchState=\(watchState), cannot sync applicationContext (includeTiming=\(includeTiming))")
            #endif
            logConn.warning("BLOCKING SYNC: watchState=\(self.watchState), cannot sync applicationContext")
            // This prevents the main thread blocking that causes UI freezes
            return
        }
        
        let now = Date().timeIntervalSince1970
        if throttleSeconds > 0, now - lastContextSentAt < throttleSeconds { 
            #if DEBUG
            print("📱 Throttling application context push (throttle: \(throttleSeconds)s)")
            #endif
            return 
        }
        
        let contextToSend = context ?? buildContext(includeTiming: includeTiming, includeAudiobook: includeAudiobook)

        // Context deduplication - avoid sending identical contexts
        let contextHash = hashContext(contextToSend)
        if contextHash == lastContextHash && !includeTiming {
            #if DEBUG
            print("📱 Skipping identical context push (hash: \(contextHash.prefix(8))...)")
            #endif
            return
        }

        // Log context contents for debugging
        #if DEBUG
        print("📱 Pushing application context with \(contextToSend.keys.count) keys: \(contextToSend.keys)")
        #endif
        if let audiobookData = contextToSend["audiobook"] as? [String: Any],
           let title = audiobookData["title"] as? String {
            #if DEBUG
            print("📱 Context includes audiobook: \(title)")
            #endif
        }

        // When the watch is currently unreachable, queue a lightweight fallback delivery
        if !session.isReachable {
            enqueueUserInfoSync(from: contextToSend, includeTiming: includeTiming)
        }

        // Move the actual WCSession operation to background queue to prevent main thread blocking
        watchSyncQueue.async { [weak self] in
            guard let self = self else { return }
            
            do {
                try session.updateApplicationContext(contextToSend)
                
                // Update state on main queue
                DispatchQueue.main.async {
                    self.lastContextSentAt = now
                    self.lastContextHash = contextHash // Store hash after successful push
                    #if DEBUG
                    print("✅ Successfully pushed applicationContext to Watch (timing=\(includeTiming)) hash=\(contextHash.prefix(8))")
                    #endif
                    self.logConn.info("✅ Pushed applicationContext to Watch (timing=\(includeTiming))")
                    
                    // Verify the context was set
                    let retrievedContext = session.applicationContext
                    if retrievedContext.isEmpty {
                        #if DEBUG
                        print("⚠️ Warning: Application context appears empty after update")
                        #endif
                        self.logConn.warning("Application context appears empty after update")
                    } else {
                        #if DEBUG
                        print("✅ Application context verified - contains \(retrievedContext.keys.count) keys")
                        #endif
                    }
                }
                
            } catch {
                // Handle errors on main queue
                DispatchQueue.main.async {
                    #if DEBUG
                    print("❌ Failed to update applicationContext: \(error)")
                    #endif
                    #if DEBUG
                    print("❌ Context update error domain: \((error as NSError).domain)")
                    #endif
                    #if DEBUG
                    print("❌ Context update error code: \((error as NSError).code)")
                    #endif
                    self.logConn.error("❌ Failed to update applicationContext: \(error.localizedDescription)")

                    // Always enqueue the fallback user info payload when update fails
                    self.enqueueUserInfoSync(from: contextToSend, includeTiming: includeTiming)
                    
                    // Only retry if timing data was included and it's a transient error
                    let nsError = error as NSError
                    let shouldRetry = includeTiming && 
                                     nsError.domain == "WCErrorDomain" && 
                                     nsError.code != 7006 // Don't retry "Watch app not installed" errors
                    
                    if shouldRetry {
                        #if DEBUG
                        print("📱 Retrying context update without timing data in 2 seconds...")
                        #endif
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            self.pushApplicationContext(includeTiming: false, throttleSeconds: 0)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Context Optimization
    
    private func enqueueUserInfoSync(from context: [String: Any], includeTiming: Bool) {
        guard let session = session else { return }

        // Build a trimmed payload that is property list safe and focused on sync-critical fields
        var payload: [String: Any] = [
            "action": context["action"] as? String ?? "playbackStatus",
            "sentAt": context["sentAt"] ?? Date().timeIntervalSince1970,
            "epoch": context["epoch"] as? String ?? sessionEpoch,
            "seq": context["seq"] ?? nextSeq()
        ]

        if let isPlaying = context["isPlaying"] as? Bool {
            payload["isPlaying"] = isPlaying
        }
        if let playbackRate = context["playbackRate"] as? Float {
            payload["playbackRate"] = playbackRate
        }
        if let sleepTimerActive = context["sleepTimerActive"] as? Bool {
            payload["sleepTimerActive"] = sleepTimerActive
        }
        if let sleepTimerRemaining = context["sleepTimerRemaining"] as? Double {
            payload["sleepTimerRemaining"] = sleepTimerRemaining
        }

        if includeTiming {
            if let currentTime = context["currentTime"] as? Double {
                payload["currentTime"] = currentTime
            }
            if let duration = context["duration"] as? Double {
                payload["duration"] = duration
            }
            if let progress = context["progress"] as? Double {
                payload["progress"] = progress
            }
        }

        if let audiobook = context["audiobook"] as? [String: Any] {
            if let id = audiobook["id"] {
                payload["audiobookId"] = id
            }
            let bookStub = Self.audiobookUserInfoStub(from: audiobook, includeTiming: includeTiming)
            if !bookStub.isEmpty {
                payload["audiobook"] = bookStub
            }
        }

        let now = Date().timeIntervalSince1970
        let payloadHash = hashContext(payload, includeTimingKeys: true)
        if payloadHash == lastUserInfoHash && (now - lastUserInfoSentAt) < userInfoThrottle {
            #if DEBUG
            print("📱 Skipping duplicate userInfo sync (hash: \(payloadHash.prefix(8))…)")
            #endif
            return
        }

        lastUserInfoHash = payloadHash
        lastUserInfoSentAt = now

        watchSyncQueue.async { [weak self] in
            guard let self = self else { return }
            let transfer = session.transferUserInfo(payload)
            DispatchQueue.main.async {
                self.logConn.info("📬 Queued userInfo sync to Watch (id=\(transfer.hash))")
            }
        }
    }

    static func audiobookUserInfoStub(from audiobook: [String: Any], includeTiming: Bool) -> [String: Any] {
        var bookStub: [String: Any] = [:]
        if let id = audiobook["id"] { bookStub["id"] = id }
        if let title = audiobook["title"] { bookStub["title"] = title }
        if let author = audiobook["author"] { bookStub["author"] = author }
        if includeTiming, let duration = audiobook["duration"] { bookStub["duration"] = duration }
        if let bookmarks = audiobook["bookmarks"] as? [[String: Any]] {
            bookStub["bookmarks"] = bookmarks
        }
        return bookStub
    }

    private func hashContext(_ context: [String: Any], includeTimingKeys: Bool = false) -> String {
        // Create a stable hash of the context for deduplication
        var hashableString = ""

        // Add key components that matter for sync state
        if let isPlaying = context["isPlaying"] as? Bool {
            hashableString += "playing:\(isPlaying)|"
        }
        if let rate = context["playbackRate"] as? Float {
            hashableString += "rate:\(rate)|"
        }
        if let sleepActive = context["sleepTimerActive"] as? Bool {
            hashableString += "sleep:\(sleepActive)|"
        }

        // Add audiobook info
        if let audiobook = context["audiobook"] as? [String: Any] {
            if let id = audiobook["id"] as? String {
                hashableString += "book:\(id)|"
            }
            if let title = audiobook["title"] as? String {
                hashableString += "title:\(title.prefix(20))|"
            }
            if includeTimingKeys {
                if let duration = audiobook["duration"] {
                    hashableString += "dur:\(duration)|"
                }
                if let bookmarkCount = (audiobook["bookmarks"] as? [[String: Any]])?.count {
                    hashableString += "bm:\(bookmarkCount)|"
                }
            }
        }

        if includeTimingKeys {
            if let currentTime = context["currentTime"] as? Double {
                hashableString += "time:\(String(format: "%.3f", currentTime))|"
            }
            if let progress = context["progress"] as? Double {
                hashableString += "prog:\(String(format: "%.4f", progress))|"
            }
            if let sentAt = context["sentAt"] {
                hashableString += "sent:\(sentAt)|"
            }
        }

        var hasher = Hasher()
        hasher.combine(hashableString)
        return String(hasher.finalize())
    }
    
    // MARK: - Cache Management
    
    private func clearArtworkCache() {
        artworkCacheQueue.async { [weak self] in
            guard let self = self else { return }
            Task { @MainActor in
                self.artworkCache.removeAll()
            }
        }
    }
    
    private func removeFromArtworkCache(audiobookId: String) {
        artworkCacheQueue.async { [weak self] in
            guard let self = self else { return }
            Task { @MainActor in
                self.artworkCache.removeValue(forKey: audiobookId)
            }
        }
    }

    private func generateDetailedSyncStatus(from message: [String: Any]) -> [String: Any] {
        logConn.info("📊 FORCE SYNC: Generating detailed sync status for Watch")

        let source = message["from"] as? String ?? "unknown"
        var syncSummary = WatchSyncCoordinator.shared.makeWatchSyncDiagnosticsSummary(requestSource: source)

        if let session = session {
            syncSummary["outstandingTransfers"] = session.outstandingFileTransfers.count
            syncSummary["sessionReachable"] = session.isReachable
            syncSummary["sessionActivated"] = session.activationState == .activated
        }

        return syncSummary
    }
    
    // MARK: - Lane-based Sync Implementation
    
    private func nextLaneSeq(_ lane: SyncLane) -> Int64 {
        let current = laneSequences[lane] ?? 0
        let next = current + 1
        laneSequences[lane] = next
        return next
    }
    
    private func canSendOnLane(_ lane: SyncLane, force: Bool = false) -> Bool {
        guard canSendPlaybackUpdates else { return false }
        guard !force else { return true }
        guard session != nil else { return false }

        let now = Date().timeIntervalSince1970
        let lastSent = lastLaneSentAt[lane] ?? 0
        let canSend = (now - lastSent) >= lane.throttleInterval
        
        if !canSend {
            laneMetrics[lane, default: LaneMetrics()].recordSkipped(reason: "throttle")
        }
        
        return canSend
    }
    
    /// Call when the iPhone Continue Listening list changes so the next tick picks up fresh data.
    func invalidateContinueListeningCache() {
        continueListeningCacheBuiltAt = 0
    }

    func invalidateOnDeckCache() {
        onDeckCacheBuiltAt = 0
    }

    func invalidatePlaylistsCache() {
        playlistsCacheBuiltAt = 0
    }

    nonisolated private static func onDeckEntry(for episode: Episode) -> [String: Any]? {
        guard let id = episode.id, !episode.isPlayed, !episode.isArchivedFromOnDeck else { return nil }
        var entry: [String: Any] = [
            "id": id.uuidString,
            "contentType": "podcastEpisode",
            "position": episode.currentTime,
            "duration": episode.duration
        ]
        // When the position was last updated (same field Continue Listening uses), so the Watch can
        // pick the newer of its own and the phone's position when it starts the episode.
        if let playedDate = episode.playedDate {
            entry["positionUpdatedAt"] = playedDate.timeIntervalSince1970
        }
        if let title = episode.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            entry["title"] = title
        }
        if let podcastTitle = episode.podcast?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !podcastTitle.isEmpty {
            entry["subtitle"] = podcastTitle
        }
        return entry
    }

    nonisolated private static func buildOnDeckPayload(in context: NSManagedObjectContext) -> [[String: Any]] {
        // On Deck is the seeded `onDeck` system smart playlist (plan §5/§7 —
        // watch-sync iOS repoint). Resolve its episodes directly; no
        // OnDeckItem join persistence.
        return SmartPlaylistSystemKey.onDeck.resolveEpisodes(in: context, caller: .watchPayload).compactMap { onDeckEntry(for: $0) }
    }

    nonisolated private static func buildContinueListeningPayload(in context: NSManagedObjectContext) -> [[String: Any]] {
        let now = Date()
        let audiobookCutoff = Calendar.current.date(byAdding: .day, value: -30, to: now) ?? .distantPast
        let episodeCutoff = Calendar.current.date(byAdding: .day, value: -7, to: now) ?? .distantPast

        let audiobookRequest: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        audiobookRequest.predicate = NSPredicate(format: "currentTime > 0 AND isCompleted == NO")
        audiobookRequest.sortDescriptors = [NSSortDescriptor(keyPath: \Audiobook.lastPlayedDate, ascending: false)]
        audiobookRequest.fetchLimit = 20

        let episodeRequest: NSFetchRequest<Episode> = Episode.fetchRequest()
        // `isArchivedFromOnDeck == NO` keeps episodes dismissed via the Watch "Remove"
        // swipe out of Continue Listening, even though they retain their position.
        episodeRequest.predicate = NSPredicate(
            format: "currentTime > 0 AND isPlayed == NO AND isArchivedFromOnDeck == NO AND (duration == 0 OR currentTime < duration * %f)",
            PlaybackCompletionPolicy.podcastCompletionThreshold
        )
        episodeRequest.sortDescriptors = [NSSortDescriptor(keyPath: \Episode.playedDate, ascending: false)]
        episodeRequest.fetchLimit = 20

        guard let audiobooks = try? context.fetch(audiobookRequest),
              let episodes = try? context.fetch(episodeRequest) else {
            return []
        }

        var merged: [(payload: [String: Any], lastPlayed: Date)] = []
        merged.reserveCapacity(audiobooks.count + episodes.count)

        for book in audiobooks {
            guard let id = book.id else { continue }
            let lastPlayed = book.lastPlayedDate ?? .distantPast
            guard lastPlayed >= audiobookCutoff || book.lastPlayedDate == nil else { continue }

            var entry: [String: Any] = [
                "id": id.uuidString,
                "contentType": "audiobook",
                "position": book.currentTime,
                "duration": book.duration,
                "positionUpdatedAt": lastPlayed.timeIntervalSince1970
            ]
            if let title = book.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                entry["title"] = title
            }
            if let author = book.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
                entry["subtitle"] = author
            }
            if let artworkData = compactArtworkData(from: book.artwork) {
                entry["artworkData"] = artworkData.base64EncodedString()
            }
            merged.append((entry, lastPlayed))
        }

        for episode in episodes {
            guard let id = episode.id else { continue }
            let lastPlayed = episode.playedDate ?? .distantPast
            guard lastPlayed >= episodeCutoff || episode.playedDate == nil else { continue }

            var entry: [String: Any] = [
                "id": id.uuidString,
                "contentType": "podcastEpisode",
                "position": episode.currentTime,
                "duration": episode.duration,
                "positionUpdatedAt": lastPlayed.timeIntervalSince1970
            ]
            if let title = episode.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                entry["title"] = title
            }
            if let podcastTitle = episode.podcast?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !podcastTitle.isEmpty {
                entry["subtitle"] = podcastTitle
            }
            if let artworkData = compactArtworkData(from: episode.playableArtwork ?? episode.podcast?.artworkData) {
                entry["artworkData"] = artworkData.base64EncodedString()
            }
            merged.append((entry, lastPlayed))
        }

        merged.sort { $0.lastPlayed > $1.lastPlayed }
        return Array(merged.prefix(10).map(\.payload))
    }

    /// Returns a serialised Continue Listening list for Watch, using a 30s cache.
    /// Runs synchronously on a background context — must be called off the tick's hot path,
    /// so we pre-build and cache the result.
    private func continueListeningPayload() -> [[String: Any]] {
        let now = Date().timeIntervalSince1970
        guard now - continueListeningCacheBuiltAt > continueListeningCacheTTL else {
            return cachedContinueListeningPayload
        }

        let context = PersistenceController.shared.container.newBackgroundContext()
        var result: [[String: Any]] = []
        context.performAndWait {
            result = Self.buildContinueListeningPayload(in: context)
        }

        cachedContinueListeningPayload = result
        continueListeningCacheBuiltAt = now
        return result
    }

    /// Returns a serialised On Deck list for Watch, using a 60s cache.
    /// On Deck = the seeded `onDeck` system smart playlist, resolved via SmartPlaylistResolver.
    private func onDeckPayload() -> [[String: Any]] {
        let now = Date().timeIntervalSince1970
        guard now - onDeckCacheBuiltAt > onDeckCacheTTL else {
            return cachedOnDeckPayload
        }

        let context = PersistenceController.shared.container.newBackgroundContext()
        var result: [[String: Any]] = []

        context.performAndWait {
            result = Self.buildOnDeckPayload(in: context)
        }

        cachedOnDeckPayload = result
        onDeckCacheBuiltAt = now
        return result
    }

    nonisolated private static func buildPlaylistsPayload(in context: NSManagedObjectContext) -> [[String: Any]] {
        let request = NSFetchRequest<Playlist>(entityName: "Playlist")
        request.predicate = NSPredicate(format: "syncToWatch == YES")
        request.sortDescriptors = [NSSortDescriptor(key: "updatedAt", ascending: false)]
        request.relationshipKeyPathsForPrefetching = ["items", "items.episode", "items.podcast"]
        guard let playlists = try? context.fetch(request) else { return [] }

        let limit = AppPreferences.watchPlaylistSyncLimit()
        return playlists.compactMap { playlist -> [String: Any]? in
            guard let id = playlist.id, let title = playlist.title else { return nil }

            // Same capped set the readiness downloader and transfer queue use, so the
            // Watch keeps exactly what the phone syncs and prunes nothing it shouldn't.
            //
            // Archived episodes are filtered here so the Watch's Remove swipe behaves
            // consistently across all its screens. `SmartPlaylistSystemKey.resolveEpisodes`
            // deliberately applies the archive filter only to the On Deck system playlist —
            // that scoping is intentional and stays untouched, so this filter is applied to
            // the Watch payload only and does not change iPhone playlist semantics.
            let items = playlist.watchSyncEpisodes(limit: limit, caller: .watchPayload)
                .filter { !$0.isArchivedFromOnDeck }
                .enumerated()
                .compactMap { index, episode in
                    playlistEpisodeEntry(for: episode, sortOrder: index)
                }

            return [
                "id": id.uuidString,
                "title": title,
                "kind": playlist.playlistKind.rawValue,
                "syncToWatch": true,
                "items": items
            ]
        }
    }

    nonisolated private static func playlistEpisodeEntry(for episode: Episode, sortOrder: Int) -> [String: Any]? {
        guard let episodeId = episode.id else { return nil }
        return [
            "episodeId": episodeId.uuidString,
            "kind": "episode",
            "sortOrder": sortOrder,
            "title": episode.title ?? "",
            "podcastTitle": episode.podcast?.title ?? ""
        ]
    }

    /// Returns serialised syncToWatch playlists for Watch, using a 60s cache.
    private func playlistsPayload() -> [[String: Any]] {
        let now = Date().timeIntervalSince1970
        guard now - playlistsCacheBuiltAt > playlistsCacheTTL else {
            return cachedPlaylistsPayload
        }

        let context = PersistenceController.shared.container.newBackgroundContext()
        var result: [[String: Any]] = []
        context.performAndWait {
            result = Self.buildPlaylistsPayload(in: context)
        }

        cachedPlaylistsPayload = result
        playlistsCacheBuiltAt = now
        return result
    }

    nonisolated private static func buildSyncedContentPayload(in context: NSManagedObjectContext) -> [String: Any] {
        let audiobookRequest = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        // Traverse the watchSyncState relationship — shouldSyncToWatch is a computed Swift
        // property, not a Core Data attribute, so it can't be used in an NSPredicate directly.
        audiobookRequest.predicate = NSPredicate(format: "watchSyncState.shouldSync == YES")
        let audiobookIds = (try? context.fetch(audiobookRequest))?.compactMap { $0.id?.uuidString } ?? []

        let episodeRequest = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        episodeRequest.predicate = NSPredicate(format: "shouldSync == YES")
        let episodeIds = (try? context.fetch(episodeRequest))?.compactMap { $0.episode?.id?.uuidString } ?? []

        return [
            "audiobookIds": audiobookIds,
            "episodeIds": episodeIds
        ]
    }

    /// Returns the set of audiobook/episode IDs the user has explicitly marked to sync to Watch,
    /// using a 60s cache. Sent alongside the authoritative library so the Watch never prunes
    /// content the user asked for, even if it hasn't been played yet or fell out of the
    /// Continue Listening / On Deck windows.
    private func syncedContentPayload() -> [String: Any] {
        let now = Date().timeIntervalSince1970
        guard now - syncedContentCacheBuiltAt > syncedContentCacheTTL else {
            return cachedSyncedContentPayload
        }

        let context = PersistenceController.shared.container.newBackgroundContext()
        var result: [String: Any] = [:]
        context.performAndWait {
            result = Self.buildSyncedContentPayload(in: context)
        }

        cachedSyncedContentPayload = result
        syncedContentCacheBuiltAt = now
        return result
    }

    /// Builds the authoritative library list (Continue Listening + On Deck + Playlists + explicitly
    /// synced content) to send to Watch. Watch uses this to prune local files that are no longer
    /// relevant — content in `syncedContent` must never be pruned by this payload alone.
    func authoritativeLibraryPayload() -> [String: Any] {
        return [
            "continueListening": continueListeningPayload(),
            "onDeck": onDeckPayload(),
            "playlists": playlistsPayload(),
            "syncedContent": syncedContentPayload()
        ]
    }

    private func sendTick(force: Bool = false) {
        guard canSendPlaybackUpdates else { return }
        guard canSendOnLane(.playbackTick, force: force) else { return }
        
        let audioManager = AudioManager.shared
        let currentState = TickState(
            isPlaying: audioManager.isPlaying,
            playbackRate: audioManager.playbackRate,
            currentTime: audioManager.currentTime,
            duration: audioManager.duration,
            chapterIndex: getCurrentChapterIndex(for: audioManager.currentTime, audiobook: audioManager.currentAudiobook)
        )
        
        // Deduplicate identical states
        if !force && currentState == lastTickState {
            laneMetrics[.playbackTick, default: LaneMetrics()].recordSkipped(reason: "dedupe")
            return
        }
        
        let payload: [String: Any] = [
            "lane": SyncLane.playbackTick.rawValue,
            "seq": nextLaneSeq(.playbackTick),
            "epoch": sessionEpoch,
            "sentAt": Date().timeIntervalSince1970,
            "isPlaying": currentState.isPlaying,
            "playbackRate": currentState.playbackRate,
            "currentTime": currentState.currentTime,
            "duration": currentState.duration,
            "skipForwardInterval": audioManager.skipForwardInterval,
            "skipBackwardInterval": audioManager.skipBackwardInterval,
            "watchMaxSyncSpaceMB": AppPreferences.watchMaxSyncSpaceMB(),
            "resumeRewindEnabled": AppPreferences.resumeRewindEnabled(),
            "resumeRewindThreshold": AppPreferences.resumeRewindThreshold(),
            "resumeRewindAmount": AppPreferences.resumeRewindAmount()
        ]
        
        var finalPayload = payload
        if let chapterIndex = currentState.chapterIndex {
            finalPayload["currentChapterIndex"] = chapterIndex
        }
        appendCurrentContentMetadata(into: &finalPayload, audioManager: audioManager)

        pushLaneMessage(.playbackTick, payload: finalPayload)
        lastTickState = currentState

    }
    
    private func sendChangeEvent(playbackRate: Float? = nil, sleepTimerActive: Bool? = nil, sleepTimerRemaining: TimeInterval? = nil, seekTime: TimeInterval? = nil, force: Bool = false) {
        guard canSendPlaybackUpdates else { return }
        guard canSendOnLane(.changeEvent, force: force) else { return }
        
        let audioManager = AudioManager.shared
        let changeState = ChangeState(
            playbackRate: playbackRate,
            sleepTimerActive: sleepTimerActive,
            sleepTimerRemaining: sleepTimerRemaining,
            seekTime: seekTime
        )
        
        // Skip if no actual changes
        if !force && changeState == lastChangeState && playbackRate == nil && sleepTimerActive == nil && seekTime == nil {
            return
        }
        
        var payload: [String: Any] = [
            "lane": SyncLane.changeEvent.rawValue,
            "seq": nextLaneSeq(.changeEvent),
            "epoch": sessionEpoch,
            "sentAt": Date().timeIntervalSince1970,
            "currentTime": audioManager.currentTime,
            "isPlaying": audioManager.isPlaying,
            "skipForwardInterval": audioManager.skipForwardInterval,
            "skipBackwardInterval": audioManager.skipBackwardInterval,
            "watchMaxSyncSpaceMB": AppPreferences.watchMaxSyncSpaceMB()
        ]
        
        if let rate = playbackRate { payload["playbackRate"] = rate }
        if let active = sleepTimerActive { payload["sleepTimerActive"] = active }
        if let remaining = sleepTimerRemaining { payload["sleepTimerRemaining"] = remaining }
        if let time = seekTime { payload["seekTime"] = time }
        appendCurrentContentMetadata(into: &payload, audioManager: audioManager)
        
        pushLaneMessage(.changeEvent, payload: payload)
        lastChangeState = changeState
        
        logConn.info("sendChangeEvent: rate=\(String(describing: playbackRate)), sleep=\(String(describing: sleepTimerActive)), seek=\(String(describing: seekTime))")
    }
    
    private func sendSnapshot(for audiobook: Audiobook? = nil, force: Bool = false) {
        guard canSendOnLane(.metadataSnapshot, force: force) else { return }
        guard let audiobook = audiobook ?? AudioManager.shared.currentAudiobook else { return }

        // Skip expensive serialization if watch not reachable (will be queued via updateApplicationContext)
        guard canSendPlaybackUpdates else {
            #if DEBUG
            print("📱 Skipping snapshot serialization - watch not available")
            #endif
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.sendSnapshotAsync(audiobook: audiobook, force: force)
        }
    }

    private func sendSnapshotAsync(audiobook: Audiobook, force: Bool) async {
        // Get cached or fresh serialized data (may await AVFoundation metadata read)
        let serializedData = await getCachedSerializedData(for: audiobook)

        let payload: [String: Any] = [
            "lane": SyncLane.metadataSnapshot.rawValue,
            "seq": nextLaneSeq(.metadataSnapshot),
            "epoch": sessionEpoch,
            "sentAt": Date().timeIntervalSince1970,
            "audiobook": [
                "id": audiobook.id?.uuidString ?? UUID().uuidString,
                "title": audiobook.title ?? "",
                "author": audiobook.author ?? "",
                "duration": audiobook.duration,
                "isCompleted": audiobook.isCompleted,
                "lastPlayedDate": audiobook.lastPlayedDate?.timeIntervalSince1970 ?? 0,
                "dateAdded": audiobook.dateAdded?.timeIntervalSince1970 ?? 0,
                "chapters": serializedData.chapters,
                "bookmarks": serializedData.bookmarks,
                "segments": serializedData.segments,
                "artwork": artworkBase64(for: audiobook)
            ]
        ]

        if let session, !session.isReachable {
            enqueueUserInfoSync(from: payload, includeTiming: false)
        }

        pushLaneMessage(.metadataSnapshot, payload: payload)
        logConn.info("sendSnapshot: \(audiobook.title ?? "Unknown") with \(serializedData.chapters.count) chapters")
    }
    
    private func pushLaneMessage(_ lane: SyncLane, payload: [String: Any]) {
        guard let session = session, session.isWatchAppInstalled else { return }
        
        let now = Date().timeIntervalSince1970
        lastLaneSentAt[lane] = now
        
        do {
            try session.updateApplicationContext(payload)
            
            // Estimate payload size and record metrics
            let payloadSize = estimatePayloadSize(payload)
            laneMetrics[lane, default: LaneMetrics()].recordSent(payloadSize: payloadSize)
            
            #if DEBUG
            print("📱 Sent \(lane.rawValue) lane message (seq=\(payload["seq"] ?? "?"), ~\(payloadSize) bytes)")
            #endif
            logConn.info("Sent \(lane.rawValue): seq=\(String(describing: payload["seq"] ?? "?")), size=\(payloadSize)")
        } catch {
            #if DEBUG
            print("📱 Failed to send \(lane.rawValue) message: \(error.localizedDescription)")
            #endif
            logConn.error("Failed to send \(lane.rawValue) message: \(error.localizedDescription)")
        }
    }
    
    private func estimatePayloadSize(_ payload: [String: Any]) -> Int {
        // Rough estimate of JSON payload size
        do {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [])
            return data.count
        } catch {
            // Fallback estimate
            return payload.keys.count * 50 // rough average
        }
    }
    
    // MARK: - Metrics Reporting
    
    public func getSyncMetrics() -> [String: Any] {
        var report: [String: Any] = [:]
        
        for (lane, metrics) in laneMetrics {
            report[lane.rawValue] = [
                "messagesSent": metrics.messagesSent,
                "bytesApprox": metrics.bytesApprox,
                "dedupeSkips": metrics.dedupeSkips,
                "throttleSkips": metrics.throttleSkips,
                "lastSentAt": metrics.lastSentAt
            ]
        }
        
        return report
    }
    
    public func logSyncHealth() {
        #if DEBUG
        print("📊 Sync Health Report:")
        #endif
        
        let now = Date().timeIntervalSince1970
        for lane in SyncLane.allCases {
            let metrics = laneMetrics[lane] ?? LaneMetrics()
            let timeSinceLastSend = now - metrics.lastSentAt
            
            #if DEBUG
            print("  \(lane.rawValue.uppercased()): \(metrics.messagesSent) sent (~\(metrics.bytesApprox) bytes total)")
            #endif
            if metrics.dedupeSkips > 0 {
                #if DEBUG
                print("    \(metrics.dedupeSkips) dedupe skips")
                #endif
            }
            if metrics.throttleSkips > 0 {
                #if DEBUG
                print("    \(metrics.throttleSkips) throttle skips")
                #endif
            }
            if metrics.lastSentAt > 0 {
                #if DEBUG
                print("    Last sent: \(String(format: "%.1f", timeSinceLastSend))s ago")
                #endif
            }
        }
    }
    
    // MARK: - Chapter Index Calculation
    private func getCurrentChapterIndex(for currentTime: TimeInterval, audiobook: Audiobook?) -> Int? {
        guard let audiobook = audiobook else { return nil }

        // Use only already-cached data — chapter index is best-effort; if not yet cached, return nil
        let audiobookId = audiobook.id?.uuidString ?? ""
        guard let cachedData = serializationCache[audiobookId] else { return nil }

        // First try chapter-based segments (most accurate)
        if !cachedData.chapters.isEmpty {
            let sortedChapters = cachedData.chapters.sorted { ($0["startTime"] as? Double ?? 0) < ($1["startTime"] as? Double ?? 0) }
            var chapterIndex = 0
            for (index, chapter) in sortedChapters.enumerated() {
                if let startTime = chapter["startTime"] as? Double, currentTime >= startTime {
                    chapterIndex = index
                } else {
                    break
                }
            }
            return chapterIndex
        }

        // Fallback to segments if no chapters
        let segments = cachedData.segments
        if !segments.isEmpty {
            let sortedSegments = segments.sorted { ($0["startTime"] as? Double ?? 0) < ($1["startTime"] as? Double ?? 0) }
            var segmentIndex = 0
            for (index, segment) in sortedSegments.enumerated() {
                if let startTime = segment["startTime"] as? Double, currentTime >= startTime {
                    segmentIndex = index
                } else {
                    break
                }
            }
            return segmentIndex
        }
        
        return nil
    }

    // MARK: - Library Data Generation

    @MainActor
    private func generateContinueListeningData() async -> [[String: Any]] {
        let context = PersistenceController.shared.container.viewContext
        return Self.buildContinueListeningPayload(in: context)
    }

    @MainActor
    private func generateOnDeckData() async -> [[String: Any]] {
        let context = PersistenceController.shared.container.viewContext
        let payload = Self.buildOnDeckPayload(in: context)
        let ids = payload.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) }
        guard !ids.isEmpty else { return [] }

        let request: NSFetchRequest<Episode> = Episode.fetchRequest()
        request.predicate = NSPredicate(format: "id IN %@", ids)

        do {
            let episodes = try context.fetch(request)
            let byID = Dictionary(uniqueKeysWithValues: episodes.compactMap { episode in
                episode.id.map { ($0, episode) }
            })

            return ids.compactMap { id in
                guard let episode = byID[id],
                      let title = episode.title else { return nil }
                let pubDateTimestamp = episode.pubDate?.timeIntervalSince1970 ?? 0
                var dict: [String: Any] = [
                    "id": id.uuidString,
                    "title": title,
                    "podcastTitle": episode.podcast?.title as Any,
                    "duration": episode.duration,
                    "currentTime": episode.currentTime,
                    "pubDate": pubDateTimestamp,
                    "hasLocalFile": episode.localFileURL != nil
                ]
                if let artworkData = compactEpisodeArtworkData(for: episode, maxDimension: 64, maxBytes: 5 * 1024) {
                    dict["artworkData"] = artworkData.base64EncodedString()
                }
                return dict
            }
        } catch {
            logConn.error("Failed to fetch On Deck episodes: \(error.localizedDescription)")
            return []
        }
    }

    @MainActor
    private func handleRemoveFromContinueListening(_ message: [String: Any]) -> [String: Any] {
        guard
            let idString = message["contentId"] as? String,
            let contentID = UUID(uuidString: idString),
            let rawContentType = message["contentType"] as? String,
            let contentType = PlaybackRestoreContentType(messageValue: rawContentType)
        else {
            return ["status": "error", "message": "Invalid parameters"]
        }

        let context = PersistenceController.shared.container.viewContext

        do {
            switch contentType {
            case .audiobook:
                let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
                request.fetchLimit = 1
                request.predicate = NSPredicate(format: "id == %@", contentID as CVarArg)
                guard let audiobook = try context.fetch(request).first else {
                    return ["status": "error", "message": "Audiobook not found"]
                }
                audiobook.currentTime = 0
            case .podcastEpisode:
                let request: NSFetchRequest<Episode> = Episode.fetchRequest()
                request.fetchLimit = 1
                request.predicate = NSPredicate(format: "id == %@", contentID as CVarArg)
                guard let episode = try context.fetch(request).first else {
                    return ["status": "error", "message": "Episode not found"]
                }
                // Same as the phone's Remove: archive, keep the position (see removeFromContinueListening).
                episode.isArchivedFromOnDeck = true
                SmartPlaylistInvalidationCenter.notifyFromAnyThread(.episodePlaybackState)
            }

            try context.save()
            NotificationCenter.default.post(name: .playbackHistoryDidChange, object: nil)
            invalidateContinueListeningCache()
            sendAuthoritativeLibraryList()
            return ["status": "ok"]
        } catch {
            logConn.error("Failed to remove item from Continue Listening: \(error.localizedDescription)")
            return ["status": "error", "message": error.localizedDescription]
        }
    }

    @MainActor
    private func handleMarkPlayedFromWatch(_ message: [String: Any]) -> [String: Any] {
        guard
            let idString = message["contentId"] as? String,
            let contentID = UUID(uuidString: idString),
            let rawContentType = message["contentType"] as? String,
            let contentType = PlaybackRestoreContentType(messageValue: rawContentType)
        else {
            return ["status": "error", "message": "Invalid parameters"]
        }

        let timestamp = message["timestamp"] as? Double ?? Date().timeIntervalSince1970
        let playedDate = Date(timeIntervalSince1970: timestamp)
        let context = PersistenceController.shared.container.viewContext

        do {
            switch contentType {
            case .audiobook:
                let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
                request.fetchLimit = 1
                request.predicate = NSPredicate(format: "id == %@", contentID as CVarArg)
                guard let audiobook = try context.fetch(request).first else {
                    return ["status": "error", "message": "Audiobook not found"]
                }

                audiobook.isCompleted = true
                audiobook.currentTime = 0
                audiobook.lastPlayedDate = playedDate
                try context.save()
                Self.recordAudiobookProgressTimestamp(for: contentID, at: timestamp)

                if AudioManager.shared.currentAudiobook?.id == contentID {
                    AudioManager.shared.currentTime = 0
                }

            case .podcastEpisode:
                let request: NSFetchRequest<Episode> = Episode.fetchRequest()
                request.fetchLimit = 1
                request.predicate = NSPredicate(format: "id == %@", contentID as CVarArg)
                guard let episode = try context.fetch(request).first else {
                    return ["status": "error", "message": "Episode not found"]
                }

                episode.isPlayed = true
                episode.isNew = false
                episode.playedDate = playedDate
                episode.currentTime = 0
                try context.save()
                Self.recordEpisodeProgressTimestamp(for: contentID, at: timestamp)
                PodcastDownloadManager.shared.handleEpisodesMarkedPlayed([episode])
                SmartPlaylistInvalidationCenter.notifyFromAnyThread(.episodePlaybackCompleted)
            }

            NotificationCenter.default.post(name: .playbackHistoryDidChange, object: nil)
            refreshWatchListCachesAfterMarkPlayed()
            logConn.info("📱 Marked \(rawContentType, privacy: .public) played from Watch: \(contentID.uuidString)")
            return ["status": "ok"]
        } catch {
            logConn.error("Failed to mark played from Watch: \(error.localizedDescription)")
            return ["status": "error", "message": error.localizedDescription]
        }
    }

    /// Removes an item from the Watch's queue surfaces **without** marking it played.
    ///
    /// Episodes are archived via `isArchivedFromOnDeck`, preserving `isPlayed` and the
    /// listening position — marking the episode unplayed later clears the flag and restores
    /// it (see `PodcastService.markAsUnplayed`). Audiobooks have no archive flag, so they
    /// only have their position cleared, matching `handleRemoveFromContinueListening`.
    @MainActor
    private func handleRemoveFromQueueFromWatch(_ message: [String: Any]) -> [String: Any] {
        guard
            let idString = message["contentId"] as? String,
            let contentID = UUID(uuidString: idString),
            let rawContentType = message["contentType"] as? String,
            let contentType = PlaybackRestoreContentType(messageValue: rawContentType)
        else {
            return ["status": "error", "message": "Invalid parameters"]
        }

        let context = PersistenceController.shared.container.viewContext

        do {
            switch contentType {
            case .audiobook:
                let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
                request.fetchLimit = 1
                request.predicate = NSPredicate(format: "id == %@", contentID as CVarArg)
                guard let audiobook = try context.fetch(request).first else {
                    return ["status": "error", "message": "Audiobook not found"]
                }

                audiobook.currentTime = 0
                try context.save()

                if AudioManager.shared.currentAudiobook?.id == contentID {
                    AudioManager.shared.currentTime = 0
                }

            case .podcastEpisode:
                let request: NSFetchRequest<Episode> = Episode.fetchRequest()
                request.fetchLimit = 1
                request.predicate = NSPredicate(format: "id == %@", contentID as CVarArg)
                guard let episode = try context.fetch(request).first else {
                    return ["status": "error", "message": "Episode not found"]
                }

                episode.isArchivedFromOnDeck = true
                try context.save()
                SmartPlaylistInvalidationCenter.notifyFromAnyThread(.episodePlaybackState)
            }

            NotificationCenter.default.post(name: .playbackHistoryDidChange, object: nil)
            refreshWatchListCachesAfterMarkPlayed()
            logConn.info("📱 Removed \(rawContentType, privacy: .public) from queue via Watch: \(contentID.uuidString)")
            return ["status": "ok"]
        } catch {
            logConn.error("Failed to remove from queue via Watch: \(error.localizedDescription)")
            return ["status": "error", "message": error.localizedDescription]
        }
    }

    private func refreshWatchListCachesAfterMarkPlayed() {
        invalidateContinueListeningCache()
        invalidateOnDeckCache()
        invalidatePlaylistsCache()
        sendAuthoritativeLibraryList()
    }

    @MainActor
    private func generateLibraryData() async -> [[String: Any]] {
        let context = PersistenceController.shared.container.viewContext
        let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(keyPath: \Audiobook.title, ascending: true)]

        do {
            let audiobooks = try context.fetch(request)
            return audiobooks.compactMap { audiobook in
                guard let id = audiobook.id,
                      let title = audiobook.title else {
                    return nil
                }

                let syncState = audiobook.syncState
                return [
                    "id": id.uuidString,
                    "title": title,
                    "author": audiobook.author as Any,
                    "duration": audiobook.duration,
                    "shouldSync": audiobook.shouldSyncToWatch,
                    "syncState": syncState?.state ?? "idle",
                    "syncProgress": syncState?.progress ?? 0.0
                ]
            }
        } catch {
            logConn.error("Failed to fetch audiobooks for library data: \(error.localizedDescription)")
            return []
        }
    }
}
