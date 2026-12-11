import SwiftUI
import WatchConnectivity
import Combine
import Foundation
import CryptoKit
import WatchKit

struct LocalItem: Identifiable, Hashable {
    let id: UUID
    let title: String
    let author: String?
    let duration: Double
    let fileSize: Int64?
    let position: Double
    let syncStatus: WatchSyncStatus
    let segmentStatuses: [WatchSyncSegmentStatus]
    let artwork: Data?

    init(id: UUID, title: String, author: String?, duration: Double, fileSize: Int64?, position: Double, syncStatus: WatchSyncStatus = .notSynced, segmentStatuses: [WatchSyncSegmentStatus] = [], artwork: Data? = nil) {
        self.id = id
        self.title = title
        self.author = author
        self.duration = duration
        self.fileSize = fileSize
        self.position = position
        self.syncStatus = syncStatus
        self.segmentStatuses = segmentStatuses
        self.artwork = artwork
    }

    var formattedFileSize: String {
        guard let fileSize = fileSize else { return "" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: fileSize)
    }

    var hasPlayableLocalAudio: Bool {
        (fileSize ?? 0) > 0
    }

    var shouldShowSyncStatus: Bool {
        switch syncStatus {
        case .synced, .notSynced:
            return false
        case .syncing, .queued, .error, .partial:
            return true
        }
    }

    var formattedElapsed: String {
        let elapsed = max(0, position)
        if duration > 0 {
            return "\(formatTime(elapsed)) of \(formatTime(duration))"
        } else {
            return formatTime(elapsed)
        }
    }

    func formatTime(_ time: Double) -> String {
        let totalSeconds = Int(max(0, time))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }
}

extension Notification.Name {
    static let watchMessageReceived = Notification.Name("watchMessageReceived")
    static let watchFileReceived = Notification.Name("watchFileReceived")
    static let watchStorageWarning = Notification.Name("watchStorageWarning")
    static let watchSyncStatusChanged = Notification.Name("watchSyncStatusChanged")
    /// Posted with `userInfo["evicted"] as? [WatchStorageManager.EvictedFile]` whenever local
    /// storage cleanup removes a tracked audiobook/episode file, so the phone can be told.
    static let watchFilesEvicted = Notification.Name("watchFilesEvicted")
}

enum PlaybackSource: Equatable {
    case localAudiobook
    case localEpisode
    case remote
}

struct PlaybackPresentationState {
    var lastActiveSource: PlaybackSource?
    var isPlaying: Bool = false
    var lastPauseDate: Date?
    var contentTitle: String?
    var contentID: UUID?

    static let recencyWindow: TimeInterval = 600

    var isEligible: Bool {
        guard lastActiveSource != nil else { return false }
        if isPlaying { return true }
        guard let paused = lastPauseDate else { return false }
        return Date().timeIntervalSince(paused) < Self.recencyWindow
    }

    var isLocalEligible: Bool {
        (lastActiveSource == .localAudiobook || lastActiveSource == .localEpisode) && isEligible
    }

    var isRemoteEligible: Bool {
        lastActiveSource == .remote && isEligible
    }

    var localSourceIsPlaying: Bool {
        (lastActiveSource == .localAudiobook || lastActiveSource == .localEpisode) && isPlaying
    }

    var remoteSourceIsPlaying: Bool {
        lastActiveSource == .remote && isPlaying
    }
}

@MainActor
class WatchViewModel: NSObject, ObservableObject, @preconcurrency WCSessionDelegate {
    enum PlaybackMode: String { case remote, local }
    enum StorageWarningSource: String {
        case none
        case freeSpace
        case budget
        case approachingBudget
    }
    @Published var presentationState = PlaybackPresentationState()
    @Published var isConnected = false
    @Published var connectionStatus = "Disconnected"
    @Published var currentAudiobook: WatchAudiobook?
    @Published var isPlaying = false
    /// Per-tick display values live here so ticks don't invalidate views observing the view model.
    let playbackClock = WatchPlaybackClock()
    /// Forwards to `playbackClock` and does not publish; views reading these must observe the clock.
    var progress: Double {
        get { playbackClock.progress }
        set { playbackClock.update(progress: newValue) }
    }
    var formattedTime: String {
        get { playbackClock.formattedTime }
        set { playbackClock.update(formattedTime: newValue) }
    }
    @Published var duration: Double = 0
    @Published var playbackRate: Float = 1.0
    @Published var skipForwardInterval: Double = 15.0
    @Published var skipBackwardInterval: Double = 15.0
    @Published var volume: Double = 1.0
    
    @Published var sleepTimerActive: Bool = false
    @Published var sleepTimerRemaining: Double = 0
    @Published var currentChapterIndex: Int = 0
    @Published var storageUsed: Int64 = 0
    @Published var storageAvailable: Int64 = 0
    @Published var mode: PlaybackMode = .remote
    @Published var storageWarning: String?
    @Published var infoMessage: String?
    @Published var isSyncing: Bool = false
    /// True when the phone went unreachable while transfers were tracked. Per-item
    /// progress state is kept (WCSession keeps delivering in the background); the
    /// active-sync spinner stops. Cleared on reachability restore (M2).
    @Published var isSyncPausedUnreachable: Bool = false
    @Published var localFilesAvailableOffline: Bool = false
    let watchLowFreeSpaceThresholdBytes: Int64 = 1024 * 1024 * 1024
    var storageWarningSource: StorageWarningSource = .none
    
    // New progress tracking properties
    @Published var transferProgressByBook: [UUID: Double] = [:]
    @Published var syncingBookIds: Set<UUID> = []
    @Published var syncingEpisodeIds: Set<UUID> = []
    @Published var transferProgressByEpisode: [UUID: Double] = [:]
    var syncTitleByBook: [UUID: String] = [:]
    @Published var localEpisodes: [WatchEpisode] = []
    @Published var playlists: [WatchPlaylistSummary] = []
    @Published var currentEpisode: WatchEpisode? = nil
    /// Device-local auto-saved recovery positions for the current audiobook (local mode safety net).
    @Published var recentPositions: [WatchBookmark] = []
    /// Toggled when a local audiobook finishes at 100%. WatchContentView watches this to pop the player.
    @Published var audiobookPlaybackDidFinish = false
    /// Toggled when a local episode finishes at 100%. WatchContentView watches this to pop the player.
    @Published var episodePlaybackDidFinish = false
    @Published var remoteContentTitle: String?
    @Published var remoteContentType: String?
    @Published var remoteContentSubtitle: String?
    var remoteContentID: UUID?

    // Segment manifests received from iPhone (by audiobookId)
    var segmentManifests: [UUID: [WatchAudioSegment]] = [:]
    let lastAudiobookKey = "watch_last_audiobook"
    /// Tracks the last position written to UserDefaults for each book during remote playback.
    /// Used to throttle writes — only persist when position moves ≥30s from last write.
    var lastPersistedRemotePositionByBook: [UUID: Double] = [:]
    var lastPersistedRemotePositionByEpisode: [UUID: Double] = [:]
    let remotePositionPersistThreshold: Double = 30.0
    /// Last time (position seconds) the local auto-bookmark safety net was updated, for throttling.
    private var lastAutoBookmarkUpdateTime: Double = -1
    private let autoBookmarkUpdateInterval: Double = 5.0
    var lastDurableProgressBackupFingerprint: String?
    var pendingInitialProgressReconciliation = false
    let storedPlaylistsKey = "iphone_playlists"
    let storedPlaylistsUpdatedAtKey = "iphone_playlists_updated_at"
    /// Episode IDs the phone's last authoritative-library payload considered "keep" — Continue
    /// Listening, On Deck, playlist episodes, and explicit sync intent. Persisted so
    /// `updateStorageInfo()` can protect exactly this set from eviction between payloads,
    /// instead of protecting every episode file that happens to be on disk (which would never
    /// shrink and would defeat storage eviction entirely once an episode's sync intent ends but
    /// its file lingers).
    let authoritativeEpisodeIdsKey = "watch_authoritative_episode_ids"
    var lastPlaylistRefreshRequestedAt: TimeInterval = 0
    var isPlaylistRefreshInFlight = false
    let playlistRefreshRequestMinInterval: TimeInterval = 60
    var autoRemoteSuppressed = false
    var autoRemoteSuppressedExpiry: Date?
    let continueListeningBookCompletionThreshold = 0.98
    let continueListeningEpisodeCompletionThreshold = 0.95
    let continueListeningLimit = 10

    struct ProgressReconciliationCandidate {
        let contentID: UUID
        let contentType: String
        let position: Double
        let positionUpdatedAt: TimeInterval
        let isPlaying: Bool
        let playbackMode: PlaybackMode

        var payload: [String: Any] {
            [
                "contentId": contentID.uuidString,
                "contentType": contentType,
                "position": position,
                "positionUpdatedAt": positionUpdatedAt,
                "isPlaying": isPlaying,
                "playbackMode": playbackMode.rawValue,
                "sourceDevice": "watch"
            ]
        }

        var backupMessage: [String: Any] {
            var message: [String: Any] = [
                "timestamp": positionUpdatedAt,
                "positionUpdatedAt": positionUpdatedAt,
                "currentTime": position,
                "source": "watchProgressHandshake"
            ]
            switch contentType {
            case "audiobook":
                message["action"] = "updatePosition"
                message["audiobookId"] = contentID.uuidString
            case "podcastEpisode":
                message["action"] = "updateEpisodePosition"
                message["episodeId"] = contentID.uuidString
            default:
                return [:]
            }
            return message
        }

        var fingerprint: String {
            "\(contentType)|\(contentID.uuidString)|\(String(format: "%.3f", position))|\(String(format: "%.3f", positionUpdatedAt))|\(isPlaying)"
        }
    }

    // MARK: - Title sanitization
    func sanitizeTitle(_ raw: String?) -> String {
        let s = raw ?? ""
        if let r = s.range(of: "\\s-\\sSegment\\s\\d+$", options: [.regularExpression]) {
            return String(s[..<r.lowerBound])
        }
        return s
    }
    
    // Computed properties for UI convenience
    var currentBookTransferProgress: Double? {
        guard let currentBook = currentAudiobook else { return nil }
        return transferProgressByBook[currentBook.id]
    }
    
    var isCurrentBookSyncing: Bool {
        guard let currentBook = currentAudiobook else { return false }
        return syncingBookIds.contains(currentBook.id)
    }
    
    // MARK: - Lane-based Sync Protocol
    
    enum SyncLane: String, CaseIterable {
        case playbackTick = "tick"        // Frequent: isPlaying, rate, time, duration, chapterIndex
        case changeEvent = "change"       // On-demand: rate/sleep/seek changes with timing
        case metadataSnapshot = "snapshot" // Rare: full audiobook metadata
    }
    
    // Per-lane sequence tracking
    var laneSequences: [SyncLane: Int64] = [:]
    var lastLaneProcessedAt: [SyncLane: TimeInterval] = [:]
    
    // Lane metrics for monitoring
    var laneMetrics: [SyncLane: WatchLaneMetrics] = [:]
    
    struct WatchLaneMetrics {
        var messagesReceived: Int = 0
        var duplicatesDropped: Int = 0
        var gapsDetected: Int = 0
        var lastProcessedAt: TimeInterval = 0
        
        mutating func recordReceived() {
            messagesReceived += 1
            lastProcessedAt = Date().timeIntervalSince1970
        }
        
        mutating func recordDuplicate() {
            duplicatesDropped += 1
        }
        
        mutating func recordGap(_ size: Int64) {
            gapsDetected += Int(size)
        }
    }
    
    // MARK: - Watch Metrics Reporting
    
    public func getWatchSyncMetrics() -> [String: Any] {
        var report: [String: Any] = [:]
        
        for (lane, metrics) in laneMetrics {
            report[lane.rawValue] = [
                "messagesReceived": metrics.messagesReceived,
                "duplicatesDropped": metrics.duplicatesDropped,
                "gapsDetected": metrics.gapsDetected,
                "lastProcessedAt": metrics.lastProcessedAt
            ]
        }
        
        return report
    }
    
    public func logWatchSyncHealth() {
        #if DEBUG
        print("⌚ Sync Health Report:")
        #endif
        
        let now = Date().timeIntervalSince1970
        for lane in SyncLane.allCases {
            let metrics = laneMetrics[lane] ?? WatchLaneMetrics()
            let timeSinceLastReceived = now - metrics.lastProcessedAt
            
            #if DEBUG
            print("  \(lane.rawValue.uppercased()): \(metrics.messagesReceived) received")
            #endif
            if metrics.duplicatesDropped > 0 {
                #if DEBUG
                print("    \(metrics.duplicatesDropped) duplicates dropped")
                #endif
            }
            if metrics.gapsDetected > 0 {
                #if DEBUG
                print("    \(metrics.gapsDetected) message gaps detected")
                #endif
            }
            if metrics.lastProcessedAt > 0 {
                #if DEBUG
                print("    Last received: \(String(format: "%.1f", timeSinceLastReceived))s ago")
                #endif
            }
        }
    }
    
    // Track last remote time to avoid jitter from out-of-order updates
    
    // MARK: - WCSession Management
    
    var session: WCSession?
    
    enum StatusRequestOrigin {
        case automatic
        case manual
    }

    var isSessionSetupComplete = false
    var connectionRetryCount = 0
    let maxConnectionRetries = 3
    var connectionRetryWorkItem: DispatchWorkItem?
    var unreachableDebounceWorkItem: DispatchWorkItem?
    var heldTransport = HeldTransportQueue()
    var heldTransportTimer: Timer?
    var lastStatusRequestSentAt: TimeInterval = 0
    let statusRequestDedupWindow: TimeInterval = 1.5
    var hasLoggedLocalTickSuppression = false
    
    func startWatchConnectivity() {
        guard WCSession.isSupported() else {
            Log.error("⌚ WCSession not supported on this device")
            return
        }
        
        // Prevent multiple setups
        if isSessionSetupComplete {
            Log.info("⌚ WCSession already set up, skipping duplicate setup")
            return
        }
        
        session = WCSession.default
        
        // Only set delegate if it's not already set to this instance
        if session?.delegate !== self {
            Log.info("🔄 WatchViewModel taking over WCSession delegate")
            session?.delegate = self
        } else {
            Log.info("⌚ WCSession delegate already set to this WatchViewModel instance")
        }
        
        Log.info("✅ DELEGATE VERIFY: Delegate set to \(String(describing: session?.delegate))")
        Log.info("📊 DELEGATE CHECK: Is delegate WatchViewModel? \(session?.delegate is WatchViewModel)")
        
        // Check if session is already activated
        if session?.activationState == .activated {
            Log.info("📋 Session was already activated, completing setup")
            completeSessionSetup()
        } else {
            Log.info("🚀 ACTIVATION: Starting WCSession activation (delegate set BEFORE activate)")
            session?.activate()
        }

        // Log initial session state
        if let session = session {
            Log.info("📊 INITIAL SESSION STATE:")
            Log.info("   🌐 activationState: \(session.activationState.rawValue)")
            Log.info("   🔗 isReachable: \(session.isReachable)")
            Log.info("   📱 outstandingFileTransfers: \(session.outstandingFileTransfers.count)")
            Log.info("   📱 hasContentPending: \(session.hasContentPending)")
        }
        
        isSessionSetupComplete = true
    }
    
    nonisolated static let launchContextMaxAge: TimeInterval = 30

    /// The application context persists across Watch launches, so its `isPlaying: true` can be
    /// hours old. If it is older than `launchContextMaxAge` (or has no timestamp), present it as
    /// paused; book/position metadata is kept and the status request corrects the rest.
    nonisolated static func contextForLaunch(_ ctx: [String: Any], now: Date = Date()) -> [String: Any] {
        let stamp = (ctx["sentAt"] as? Double) ?? (ctx["timestamp"] as? Double)
        if let stamp, now.timeIntervalSince1970 - stamp <= launchContextMaxAge { return ctx }

        func paused(_ dict: [String: Any]) -> [String: Any] {
            var out = dict
            if out["isPlaying"] != nil { out["isPlaying"] = false }
            if let state = out["state"] as? String, state.lowercased() == "playing" { out["state"] = "paused" }
            return out
        }
        var out = paused(ctx)
        if let nested = ctx["playback"] as? [String: Any] { out["playback"] = paused(nested) }
        return out
    }

    func completeSessionSetup() {
        updateConnectionStatus()
        
        // Apply any received application context immediately
        if let session = session {
            let ctx = session.receivedApplicationContext
            let hasExistingContext = !ctx.isEmpty
            
            if hasExistingContext {
                Log.connectivity("⌚ Applying existing applicationContext on setup (keys: \(Array(ctx.keys)))")
                self.handleMessage(Self.contextForLaunch(ctx))
            }
            sendPlaybackSpeeds(audioManager.playbackSpeedEntries())
            
            // Request fresh status if iPhone is already reachable (late Watch launch scenario)
            // Don't retry aggressively - sessionReachabilityDidChange will handle delayed iPhone activation
            if session.isReachable {
                Log.connectivity("⌚ iPhone already reachable - requesting fresh status (no retries)")
                requestiPhoneStatusOnce()
                attemptEpisodeArtworkBackfillIfNeeded()
            } else {
                Log.connectivity("⌚ iPhone not yet reachable - will request when sessionReachabilityDidChange fires")
            }
        }
    }
    
    func requestiPhoneStatusOnce() {
        let payload = buildStatusRequestPayload()
        guard !shouldSkipStatusRequest(for: .automatic, reason: "initialOnce", payload: payload) else { return }
        guard let session = session, session.isReachable else {
            Log.info("⌚ Cannot request status - session not ready")
            return
        }
        guard shouldSendStatusRequest(force: false, reason: "initialOnce") else { return }
        
        Log.connectivity("⌚📱 REQUESTING STATUS (single attempt - no retries)")

        enqueueDurableProgressBackupIfNeeded(payload: payload, session: session)

        session.sendMessage(payload, replyHandler: { [weak self] reply in
            Log.connectivity("⌚📱 STATUS RECEIVED: reply keys: \(Array(reply.keys))")
            DispatchQueue.main.async {
                self?.pendingInitialProgressReconciliation = false
                self?.handleMessage(reply)
            }
        }, errorHandler: { error in
            Log.error("⌚❌ REQUEST STATUS FAILED: \(error.localizedDescription) - will rely on sessionReachabilityDidChange")
            DispatchQueue.main.async { [weak self] in
                self?.pendingInitialProgressReconciliation = false
            }
            // Don't retry - let sessionReachabilityDidChange handle it when iPhone is truly ready
        })
    }
    
    func requestiPhoneStatusWithRetry(origin: StatusRequestOrigin = .automatic) {
        let payload = buildStatusRequestPayload()
        guard !shouldSkipStatusRequest(for: origin, reason: "retry", payload: payload) else { return }
        guard let session = session, session.isReachable else {
            Log.info("⌚ Cannot request status - session not ready")
            return
        }
        guard shouldSendStatusRequest(force: false, reason: "retry") else { return }
        
        // Cancel any existing retry
        connectionRetryWorkItem?.cancel()
        
        Log.connectivity("⌚📱 REQUESTING STATUS (attempt \(connectionRetryCount + 1)/\(maxConnectionRetries))")

        enqueueDurableProgressBackupIfNeeded(payload: payload, session: session)

        session.sendMessage(payload, replyHandler: { [weak self] reply in
            Log.connectivity("⌚📱 STATUS RECEIVED: reply keys: \(Array(reply.keys))")
            DispatchQueue.main.async {
                self?.pendingInitialProgressReconciliation = false
                self?.connectionRetryCount = 0
                self?.handleMessage(reply)
            }
        }, errorHandler: { [weak self] error in
            Log.error("⌚❌ REQUEST STATUS ERROR: \(error.localizedDescription)")
            DispatchQueue.main.async {
                self?.pendingInitialProgressReconciliation = false
                self?.handleStatusRequestError(error, origin: origin)
            }
        })
    }

    func buildStatusRequestPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "action": "requestStatus",
            "timestamp": Date().timeIntervalSince1970
        ]
        if let candidate = buildProgressReconciliationCandidate() {
            payload["progressCandidate"] = candidate.payload
        }
        return payload
    }

    func buildProgressReconciliationCandidate() -> ProgressReconciliationCandidate? {
        if let episode = currentEpisode, audioManager.hasLocalEpisodeFile(for: episode.id) {
            let savedPosition = UserDefaults.standard.double(forKey: "episode_position_\(episode.id.uuidString)")
            let savedUpdatedAt = UserDefaults.standard.double(forKey: "episode_position_updated_\(episode.id.uuidString)")
            let livePosition = mode == .local ? max(savedPosition, audioManager.currentTime) : savedPosition
            let liveUpdatedAt = (mode == .local && audioManager.currentTime > savedPosition + 0.5)
                ? Date().timeIntervalSince1970
                : savedUpdatedAt
            guard livePosition > 0, liveUpdatedAt > 0 else { return nil }
            return ProgressReconciliationCandidate(
                contentID: episode.id,
                contentType: "podcastEpisode",
                position: livePosition,
                positionUpdatedAt: liveUpdatedAt,
                isPlaying: mode == .local && audioManager.isPlaying,
                playbackMode: mode
            )
        }

        guard let book = currentAudiobook else { return nil }
        let preferredMode = loadPreferredMode(for: book.id)
        let shouldAssertLocalProgress = (mode == .local) || (preferredMode == .local)
        guard shouldAssertLocalProgress, audioManager.hasLocalAudioFile(for: book.id) else { return nil }

        let savedPosition = UserDefaults.standard.double(forKey: "position_\(book.id.uuidString)")
        let savedUpdatedAt = UserDefaults.standard.double(forKey: "position_updated_\(book.id.uuidString)")
        let livePosition = mode == .local ? max(savedPosition, audioManager.currentTime) : savedPosition
        let liveUpdatedAt = (mode == .local && audioManager.currentTime > savedPosition + 0.5)
            ? Date().timeIntervalSince1970
            : savedUpdatedAt
        guard livePosition > 0, liveUpdatedAt > 0 else { return nil }

        return ProgressReconciliationCandidate(
            contentID: book.id,
            contentType: "audiobook",
            position: livePosition,
            positionUpdatedAt: liveUpdatedAt,
            isPlaying: mode == .local && audioManager.isPlaying,
            playbackMode: mode == .local ? .local : preferredMode
        )
    }

    func enqueueDurableProgressBackupIfNeeded(payload: [String: Any], session: WCSession) {
        guard let candidatePayload = payload["progressCandidate"] as? [String: Any],
              let contentIDString = candidatePayload["contentId"] as? String,
              let contentID = UUID(uuidString: contentIDString),
              let contentType = candidatePayload["contentType"] as? String,
              let position = candidatePayload["position"] as? Double,
              let positionUpdatedAt = candidatePayload["positionUpdatedAt"] as? Double,
              let playbackModeRaw = candidatePayload["playbackMode"] as? String,
              let playbackMode = PlaybackMode(rawValue: playbackModeRaw),
              let isPlaying = candidatePayload["isPlaying"] as? Bool else {
            return
        }

        let candidate = ProgressReconciliationCandidate(
            contentID: contentID,
            contentType: contentType,
            position: position,
            positionUpdatedAt: positionUpdatedAt,
            isPlaying: isPlaying,
            playbackMode: playbackMode
        )
        guard candidate.fingerprint != lastDurableProgressBackupFingerprint else { return }

        let backupMessage = candidate.backupMessage
        guard !backupMessage.isEmpty else { return }
        _ = session.transferUserInfo(backupMessage)
        lastDurableProgressBackupFingerprint = candidate.fingerprint
        Log.connectivity("⌚📬 Enqueued durable progress backup for \(candidate.contentType) \(candidate.contentID.uuidString.prefix(8))")
    }

    func localEpisodeFilenames(for episodeId: UUID) -> [String] {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let prefix = "episode_\(episodeId.uuidString)"
        let files = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        return files
            .map(\.lastPathComponent)
            .filter { $0.hasPrefix(prefix) }
            .sorted()
    }
    
    func handleStatusRequestError(_ error: Error, origin: StatusRequestOrigin = .automatic) {
        connectionRetryCount += 1
        
        if connectionRetryCount < maxConnectionRetries {
            let delay = pow(2.0, Double(connectionRetryCount)) // Exponential backoff: 2s, 4s, 8s
            Log.info("⌚ Retrying status request in \(String(format: "%.1f", delay))s (attempt \(connectionRetryCount + 1)/\(maxConnectionRetries))")
            
            let workItem = DispatchWorkItem { [weak self] in
                self?.requestiPhoneStatusWithRetry(origin: origin)
            }
            connectionRetryWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        } else {
            Log.error("⌚ Max retry attempts reached - waiting for sessionReachabilityDidChange")
            connectionRetryCount = 0
            // Don't show error message - iPhone will push context when ready via sessionReachabilityDidChange
        }
    }
    var lastRemoteTime: Double = 0
    var lastRemoteUpdateAt = Date.distantPast
    var lastRemoteSeq: Int64 = -1
    var lastRemoteEpoch: String? = nil
    // Track last known iPhone playback time by audiobook
    var lastRemoteTimeByBook: [UUID: Double] = [:]
    
    // Track last user action to protect optimistic updates from stale messages
    var lastUserActionDate = Date.distantPast

    // Optimistic remote play/pause tap awaiting confirmation from the iPhone. While set,
    // older phone updates that contradict it are ignored for a short grace window.
    var pendingRemotePlayIntent: Bool?
    var pendingRemotePlayIntentAt = Date.distantPast
    var pendingRemotePlayIntentExpiryWorkItem: DispatchWorkItem?
    static let remotePlayIntentGraceInterval: TimeInterval = 2.5

    // Remote interpolation anchor
    var anchorTime: Double = 0
    var anchorDate: Date = .distantPast
    var anchorRate: Double = 1.0
    var anchorIsPlaying: Bool = false
    var displayTimer: Timer?
    var displayedTime: Double = 0
    
    // Watch Audio Manager for local playback
    let audioManager = WatchAudioManager.shared
    
    // Timer suspension for idle state optimization
    var isAppIdle: Bool = false
    var lastUserInteractionTime = Date()
    var idleDetectionTimer: Timer?
    let idleThreshold: TimeInterval = 120  // 2 minutes of inactivity
    
    // Performance monitoring
    var performanceMetrics = PerformanceMetrics()
    var performanceMonitorTimer: Timer?
    let performanceLogInterval: TimeInterval = 300  // Log every 5 minutes
    
    var lastSeekSent = Date()
    var storageTimer: Timer?
    var transferCheckTimer: Timer?
    var loadingTimeoutWorkItem: DispatchWorkItem?
    var localSleepTimer: Timer?
    var localSleepFadeTimer: Timer?
    var localSleepTimerArmed = false
    var localSleepTimerArmedContentId: UUID?
    var localSleepTimerMinutes = 0
    var localSleepFadingOut = false
    var localSleepFadeStartDate: Date?
    let localSleepFadeDuration: Double = 5.0
    let localSleepFadeTickInterval: TimeInterval = 0.1
    let localSleepExpiryRewindWindow: Double = 5.0
    // Crown activity timer no longer needed with immediate volume updates
    
    // Long pause rewind tracking — defaults match AppPreferences, overridden by phone state sync
    var pauseTimestamp: Date?
    var longPauseThreshold: TimeInterval = 300.0 // 5 minutes (matches AppPreferences default)
    var rewindAmount: TimeInterval = 10.0         // 10 seconds (matches AppPreferences default)
    var resumeRewindEnabled: Bool = true          // on by default (matches AppPreferences default)

    var cancellables = Set<AnyCancellable>()
    var lastMessageProcessTime = Date.distantPast
    var messageProcessingTask: Task<Void, Never>?

    /// Episode IDs the user has explicitly removed during this session.
    /// Used to reject in-flight file deliveries that arrive after a Watch-side removal.
    var pendingEpisodeRemovals: Set<UUID> = []
    var pendingEpisodeRemovalDates: [UUID: Date] = [:]
    let pendingEpisodeRemovalTTL: TimeInterval = 6 * 60 * 60
    let localFilePruneGracePeriod: TimeInterval = 7 * 24 * 60 * 60

    // Pending confirmations queue (sent when reachable)
    let pendingConfirmationsKey = "watch_pending_confirmations"
    let pendingOpsKey = "watch_pending_ops"
    let episodeArtworkBackfillCompletedKey = "watch_episode_artwork_backfill_v1_completed"
    let episodeArtworkMigrationCompletedKey = "watch_episode_artwork_file_migration_v1_completed"
    var transferRetryCountByBook: [UUID: Int] = [:]
    var transferRetryWorkItems: [UUID: DispatchWorkItem] = [:]
    var episodeArtworkBackfillPendingIDs: [UUID] = []
    var isEpisodeArtworkBackfillInFlight = false
    var lastNoSessionLog = Date.distantPast
    var lastStatusLog = Date.distantPast
    var lastOutstandingCount = 0
    let backgroundDeliverableActions: Set<String> = [
        "updatePlaybackState",
        "updatePosition",
        "markCompleted",
        "markPlayed",
        "removeFromQueue",
        "requestAudioFile",
        "requestSegmentTransfer",
        "requestMissingSegments",
        "createBookmark",
        "removeEpisodeFromWatch"
    ]

    /// Live transport commands must never be queued: the phone would run them whenever they
    /// finally arrive. An unreachable tap fails immediately instead.
    nonisolated static let liveTransportActions: Set<String> = ["play", "pause", "playPause", "skipForward", "skipBackward", "seek"]

    func pruneExpiredPendingEpisodeRemovals(referenceDate: Date = Date()) {
        let expiredIDs = pendingEpisodeRemovalDates.compactMap { id, recordedAt in
            referenceDate.timeIntervalSince(recordedAt) >= pendingEpisodeRemovalTTL ? id : nil
        }

        guard !expiredIDs.isEmpty else { return }
        for id in expiredIDs {
            pendingEpisodeRemovals.remove(id)
            pendingEpisodeRemovalDates.removeValue(forKey: id)
        }
    }

    func markEpisodePendingRemoval(_ episodeId: UUID, at now: Date = Date()) {
        pruneExpiredPendingEpisodeRemovals(referenceDate: now)
        pendingEpisodeRemovals.insert(episodeId)
        pendingEpisodeRemovalDates[episodeId] = now
    }

    func clearEpisodePendingRemoval(_ episodeId: UUID) {
        pendingEpisodeRemovals.remove(episodeId)
        pendingEpisodeRemovalDates.removeValue(forKey: episodeId)
    }

    func isEpisodePendingRemoval(_ episodeId: UUID, at now: Date = Date()) -> Bool {
        pruneExpiredPendingEpisodeRemovals(referenceDate: now)
        return pendingEpisodeRemovals.contains(episodeId)
    }

    override init() {
        let t0 = CFAbsoluteTimeGetCurrent()
        super.init()
        Log.info("🚀 SETUP: Initializing WatchViewModel")
        
        // Bridge outbound messages from AudioManager to this WCSession sender
        audioManager.messageHandler = { [weak self] message in
            self?.sendMessage(message, allowBackgroundDelivery: true)
        }
        audioManager.playbackSpeedChangeHandler = { [weak self] entries in
            self?.sendPlaybackSpeeds(entries)
        }
        audioManager.onAudiobookCompleted = { [weak self] audiobookId, finalTime in
            self?.handleLocalAudiobookCompletion(audiobookId: audiobookId, finalTime: finalTime)
        }
        audioManager.onUserMessage = { [weak self] message in
            self?.infoMessage = message
            self?.scheduleInfoClear()
        }
        
        // Initialize audio manager with current playback mode
        audioManager.isLocalPlaybackMode = (mode == .local)

        // Initialize MediaPlayer manager based on playback mode
        if mode == .local {
            WatchMediaPlayerManager.shared.activate()
        } else {
            WatchMediaPlayerManager.shared.deactivate()
        }
        // Volume is now controlled natively via WKInterfaceVolumeControl
        // No custom crown or sync initialization needed
        let initialVolume = Double(audioManager.volume)
        self.volume = initialVolume
        Log.info("🔊 SETUP: Initial volume set to \(String(format: "%.2f", volume)) [native WKInterfaceVolumeControl]")
        
        setupNotifications()
        setupAudioManagerObservers()
        recordUserInteraction() // start active, then release crown focus after a short idle window
        // Lightweight sync restore — single UserDefaults reads
        let tRestore = CFAbsoluteTimeGetCurrent()
        restoreLastAudiobook()
        restorePlaylists()
        restoreLaunchPlaybackContextIfNeeded()
        Log.info("⏱️ SETUP: Sync restore took \(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tRestore))s")
        
        // Initialize WCSession early to avoid "No WCSession available" errors
        // This doesn't activate connectivity but sets up the session reference
        if WCSession.isSupported() {
            session = WCSession.default
        }
        
        // Crown monitoring no longer needed with immediate volume updates
        Log.info("👑 SETUP: Using immediate volume updates - no crown monitoring needed")
        
        // Start idle detection monitoring
        startIdleDetection()
        
        // Start performance monitoring (debug-only)
        #if DEBUG
        startPerformanceMonitoring()
        #endif
        
        // DEFERRED: Heavy I/O and monitoring — runs after first frame renders
        Log.info("⏱️ SETUP: Scheduling deferred init operations")
        Task { @MainActor in
            let tDeferred = CFAbsoluteTimeGetCurrent()
            Log.playerUI("deferredInit start")

            let tMigration = CFAbsoluteTimeGetCurrent()
            migrateEpisodeArtworkOutOfUserDefaultsIfNeeded()
            Log.playerUI("deferredInit step=migrateEpisodeArtwork elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tMigration))s")

            let tEpisodes = CFAbsoluteTimeGetCurrent()
            refreshLocalEpisodes()
            Log.playerUI("deferredInit step=refreshLocalEpisodes elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tEpisodes))s count=\(localEpisodes.count)")

            let tBackfill = CFAbsoluteTimeGetCurrent()
            attemptEpisodeArtworkBackfillIfNeeded()
            Log.playerUI("deferredInit step=attemptEpisodeArtworkBackfill elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tBackfill))s")

            let tStorage = CFAbsoluteTimeGetCurrent()
            startStorageMonitoring()
            Log.playerUI("deferredInit step=startStorageMonitoring elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tStorage))s")

            let tTransfers = CFAbsoluteTimeGetCurrent()
            startTransferMonitoring()
            Log.playerUI("deferredInit step=startTransferMonitoring elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tTransfers))s")

            Log.info("⏱️ SETUP: Deferred init I/O completed in \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - tDeferred))s")
            Log.playerUI("deferredInit complete elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - tDeferred))s")
        }
        
        Log.info("⏱️ SETUP: init() completed in \(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - t0))s (heavy I/O deferred)")
    }



    func formatTime(_ time: Double) -> String {
        let hours = Int(time) / 3600
        let minutes = Int(time) / 60 % 60
        let seconds = Int(time) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }
    
    // MARK: - Chapter Index Calculation
    func updateChapterIndexBasedOnTime(_ currentTime: Double) {
        guard let chapters = currentAudiobook?.chapters, !chapters.isEmpty else { return }

        // Find the appropriate chapter based on current time
        let sortedChapters = chapters.sorted { $0.startTime < $1.startTime }
        var newChapterIndex = 0

        for (index, chapter) in sortedChapters.enumerated() {
            if currentTime >= chapter.startTime {
                newChapterIndex = index
            } else {
                break
            }
        }
        
        // Only update if the chapter has actually changed to avoid unnecessary UI updates
        if newChapterIndex != currentChapterIndex {
            let oldIndex = currentChapterIndex
            setChapterIndex(newChapterIndex)
            Log.info("⌚ Chapter index updated based on time \(String(format: "%.1f", currentTime))s: chapter \(newChapterIndex + 1) (was \(oldIndex + 1))")
        }
    }
    
    /// `@Published` fires on every assignment even when the value is equal, so write through here
    /// from tick-driven paths to redraw observers only when the chapter actually changes.
    func setChapterIndex(_ index: Int) {
        if currentChapterIndex != index { currentChapterIndex = index }
    }

    // Volume is now controlled natively via WKInterfaceVolumeControl
    
    // MARK: - Phase 2: Storage Management

    func computeStorageWarning(used: Int64, available: Int64, maxUsage: Int64, threshold: Int64) -> String? {
        if available < watchLowFreeSpaceThresholdBytes {
            storageWarningSource = .freeSpace
            return "Watch low free space"
        }
        if used >= maxUsage {
            storageWarningSource = .budget
            return "Audara sync limit reached"
        }
        if used >= threshold {
            storageWarningSource = .approachingBudget
            return "Approaching Audara sync limit"
        }
        storageWarningSource = .none
        return nil
    }
    
    func startStorageMonitoring() {
        // Update storage info immediately
        updateStorageInfo()
        
        // Only start if not idle - suspended during idle states
        guard !isAppIdle else {
            Log.info("💾 SETUP: Skipping storage monitoring - app is idle")
            return
        }
        
        // Set up timer to update storage info every 5 minutes (reduced from 30s)
        // Watch storage changes infrequently, so 30s polling was excessive
        storageTimer = Timer.scheduledTimer(withTimeInterval: 300.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateStorageInfo()
            }
        }
    }
    
    func updateStorageInfo() {
        let storage = WatchStorageManager.shared
        // Protect every audiobook we hold a segment manifest for, every episode the phone's
        // authoritative-library payload marked as keep (synced/CL/On Deck/playlist), and
        // whatever is currently loaded — not just the loaded item. Storage eviction must
        // never silently delete content the user asked to sync.
        //
        // Episode protection uses the persisted authoritative set (authoritativeEpisodeIdsKey,
        // written by pruneStaleLocalFiles whenever the phone sends an authoritative-library
        // payload), NOT every episode file on disk. Protecting all on-disk episodes would make
        // them permanently un-evictable, defeating U18 (storage budget) once an episode's sync
        // intent ends but its file lingers on disk.
        var protectedIDs = Set<UUID>(segmentManifests.keys)
        if let stored = UserDefaults.standard.array(forKey: authoritativeEpisodeIdsKey) as? [String] {
            protectedIDs.formUnion(stored.compactMap { UUID(uuidString: $0) })
        }
        if let bookId = currentAudiobook?.id { protectedIDs.insert(bookId) }
        if let episodeId = currentEpisode?.id { protectedIDs.insert(episodeId) }
        storage.setProtectedAudiobookIDs(protectedIDs)

        storage.getStorageInfoAsync { [weak self] info in
            guard let self = self else { return }
            self.storageUsed = info.used
            self.storageAvailable = info.available
            let threshold = storage.cleanupThresholdUsage
            let maxUsage = storage.maxStorageUsage

            self.storageWarning = self.computeStorageWarning(
                used: self.storageUsed,
                available: self.storageAvailable,
                maxUsage: maxUsage,
                threshold: threshold
            )

            Log.info(
                "💾 Watch Storage: used=\(self.storageUsed / (1024*1024))MB avail=\(self.storageAvailable / (1024*1024))MB max=\(maxUsage / (1024*1024))MB warningSource=\(self.storageWarningSource.rawValue)"
            )
        }
    }
    
    // MARK: - Audio Manager Integration
    
    func setupAudioManagerObservers() {
        // Sync WatchAudioManager state with WatchViewModel
        audioManager.$isPlaying
            .sink { [weak self] isPlaying in
                self?.isPlaying = isPlaying
                self?.updateLocalPresentationState(isPlaying: isPlaying)
                self?.updateDisplayTimerIfNeeded()
            }
            .store(in: &cancellables)
        
        // Debounce currentTime updates to reduce UI refresh frequency
        // High-frequency time updates can cause excessive UI refreshes
        audioManager.$currentTime
            .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] currentTime in
                guard let self = self else { return }
                let d = self.audioManager.duration
                // Only overwrite progress when we have a real duration. duration is briefly 0
                // while a load is in flight (e.g. the resume segment hasn't synced yet), and
                // stomping progress to 0 here would erase the position restored at launch.
                if d > 0 { self.progress = currentTime / d }
                self.formattedTime = self.formatTime(currentTime)

                // Update chapter index based on current time (local mode)
                if self.mode == .local {
                    self.updateChapterIndexBasedOnTime(currentTime)
                    self.updateLocalAutoBookmarkIfNeeded(currentTime)
                }
            }
            .store(in: &cancellables)
        
        audioManager.$duration
            .removeDuplicates()  // Only update when duration actually changes
            .sink { [weak self] duration in
                self?.duration = duration
            }
            .store(in: &cancellables)
        
        audioManager.$playbackRate
            .removeDuplicates()  // Only update when rate actually changes
            .sink { [weak self] rate in
                // Only update if we're in local playback mode (audio manager has content loaded)
                if self?.audioManager.duration ?? 0 > 0 {
                    self?.playbackRate = rate
                }
            }
            .store(in: &cancellables)

        audioManager.$volume
            .removeDuplicates()
            .sink { [weak self] vol in
                guard let self = self else { return }
                let newVolume = Double(vol)
                if abs(newVolume - self.volume) > 0.001 {
                    self.volume = newVolume
                }
            }
            .store(in: &cancellables)

        // Loading timeout to avoid indefinite "Preparing…"
        audioManager.$isLoading
            .sink { [weak self] loading in
                guard let self = self else { return }
                // Cancel any existing timeout
                self.loadingTimeoutWorkItem?.cancel()
                if loading {
                    let work = DispatchWorkItem { [weak self] in
                        guard let self = self else { return }
                        if self.audioManager.isLoading && self.audioManager.duration <= 0 {
                            // Stop loading and inform user
                            self.audioManager.isLoading = false
                            self.infoMessage = "Failed to load audio. Please try again."
                            self.scheduleInfoClear()
                        }
                    }
                    self.loadingTimeoutWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
                } else {
                    self.loadingTimeoutWorkItem = nil
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Playback Presentation State

    func updateLocalPresentationState(isPlaying: Bool) {
        guard mode == .local else { return }
        let source: PlaybackSource
        let title: String?
        let id: UUID?
        if currentEpisode != nil {
            source = .localEpisode
            title = currentEpisode?.title
            id = currentEpisode?.id
        } else {
            source = .localAudiobook
            title = currentAudiobook?.title
            id = currentAudiobook?.id
        }
        if isPlaying {
            presentationState.lastActiveSource = source
            presentationState.isPlaying = true
            presentationState.lastPauseDate = nil
            presentationState.contentTitle = title
            presentationState.contentID = id
        } else if presentationState.lastActiveSource == .localAudiobook
                    || presentationState.lastActiveSource == .localEpisode {
            presentationState.isPlaying = false
            presentationState.lastPauseDate = Date()
        }
    }

    func updateRemotePresentationState(isPlaying: Bool) {
        if isPlaying {
            presentationState.lastActiveSource = .remote
            presentationState.isPlaying = true
            presentationState.lastPauseDate = nil
            presentationState.contentTitle = remoteContentTitle
            presentationState.contentID = remoteContentID
        } else if presentationState.lastActiveSource == .remote {
            presentationState.isPlaying = false
            presentationState.lastPauseDate = Date()
        }
    }

    func clearPresentationStateForLocal() {
        if presentationState.lastActiveSource == .localAudiobook
            || presentationState.lastActiveSource == .localEpisode {
            presentationState.lastActiveSource = nil
            presentationState.isPlaying = false
            presentationState.lastPauseDate = nil
            presentationState.contentTitle = nil
            presentationState.contentID = nil
        }
    }

    func clearPresentationStateForRemote() {
        if presentationState.lastActiveSource == .remote {
            presentationState.lastActiveSource = nil
            presentationState.isPlaying = false
            presentationState.lastPauseDate = nil
            presentationState.contentTitle = nil
            presentationState.contentID = nil
        }
    }
    
    // MARK: - Long Pause Rewind Logic

    func applyRewindIfNeeded() {
        guard resumeRewindEnabled, let pauseTime = pauseTimestamp else {
            pauseTimestamp = nil
            return
        }

        let pauseDuration = Date().timeIntervalSince(pauseTime)
        if pauseDuration >= longPauseThreshold {
            let currentPos: Double
            switch mode {
            case .local:
                currentPos = audioManager.currentTime
            case .remote:
                currentPos = displayedTime
            }
            
            let rewindTarget = max(0, currentPos - rewindAmount)
            
            #if DEBUG
            print("⌚ Long pause detected: \(Int(pauseDuration))s - rewinding \(Int(rewindAmount))s from \(Int(currentPos))s to \(Int(rewindTarget))s")
            #endif
            
            switch mode {
            case .local:
                audioManager.seek(to: rewindTarget)
            case .remote:
                if let s = session, s.isReachable {
                    sendMessage(["action": "seek", "time": rewindTarget, "timestamp": Date().timeIntervalSince1970])
                }
            }
        }
        
        // Clear the pause timestamp after processing
        pauseTimestamp = nil
    }
    
    @MainActor
    func processAudiobookUpdate(_ incoming: WatchAudiobook, from message: [String: Any]) {
        // Validate audiobook data
        guard let title = incoming.title, !title.isEmpty else {
            Log.info("⌚ WARNING: Received audiobook with invalid/empty title, ignoring")
            return
        }

        // Keep playback contexts mutually exclusive.
        if mode == .local, currentEpisode != nil {
            Log.info("⌚ Local episode playback active; ignoring remote audiobook update")
            return
        }

        // Capture state for background work
        let isLocalMode = (mode == .local)
        let existingBook = currentAudiobook
        let hadEpisode = currentEpisode != nil
        let remoteTime: Double? = {
            if let t = message["currentTime"] as? Double { return t }
            if let p = message["progress"] as? Double, let d = message["duration"] as? Double {
                return max(0, min(1, p)) * d
            }
            return nil
        }()

        // Clear episode context synchronously (lightweight)
        if hadEpisode { currentEpisode = nil }

        // Offload heavy merging and persistence to background.
        // Only final @Published assignments happen on MainActor, batched into a single update.
        Task.detached { [weak self, incoming] in
            guard let self = self else { return }

            let computed = await self.computeMergedBook(
                incoming: incoming,
                existing: existingBook,
                isLocalMode: isLocalMode
            )

            guard let result = computed else { return }

            // Batch ALL @Published property updates into a single MainActor dispatch
            // to avoid cascading view re-renders
            await MainActor.run { [weak self] in
                guard let self = self else { return }
                self.currentAudiobook = result.book

                if !result.isLocal {
                    self.remoteContentType = "audiobook"
                    self.remoteContentID = result.book.id
                    self.remoteContentTitle = self.sanitizeTitle(result.book.title)
                    self.remoteContentSubtitle = result.book.author
                    if let t = remoteTime {
                        self.lastRemoteTimeByBook[result.book.id] = t
                    }
                }

                self.pruneSegmentManifestCache()
            }

            // Persistence off the main actor
            await self.persistBookAsync(result.book)

            // Background snapshot persistence
            do {
                try await WatchPersistenceManager.shared.saveSnapshotAsync(result.book)
            } catch {
                Log.error("⌚ Failed to persist snapshot for \(result.book.id.uuidString): \(error.localizedDescription)")
            }
        }
    }

    /// Result of computing a merged audiobook update.
    private struct AudiobookMergeResult {
        let book: WatchAudiobook
        let isLocal: Bool
    }

    /// Computes the merged audiobook off the main actor.  All pure data manipulation,
    /// no @Published access.  Returns nil if the update should be ignored.
    private nonisolated func computeMergedBook(
        incoming: WatchAudiobook,
        existing: WatchAudiobook?,
        isLocalMode: Bool
    ) async -> AudiobookMergeResult? {
        if isLocalMode {
            guard let current = existing else {
                // No current book but in local mode: accept incoming
                return AudiobookMergeResult(book: incoming, isLocal: true)
            }
            // Ignore updates for a different book while playing locally
            guard current.id == incoming.id else {
                Log.info("⌚ Local mode active; ignoring remote audiobook for different ID")
                return nil
            }
            // Merge: prefer non-empty incoming fields but never erase chapters/segments/bookmarks
            let merged = WatchAudiobook(
                id: incoming.id,
                title: (incoming.title?.isEmpty == false ? incoming.title : current.title),
                author: (incoming.author?.isEmpty == false ? incoming.author : current.author),
                coverImageData: current.artwork ?? incoming.artwork,
                duration: incoming.duration > 0 ? incoming.duration : current.duration,
                chapters: incoming.chapters.isEmpty ? current.chapters : incoming.chapters,
                bookmarks: incoming.hasBookmarkPayload ? incoming.bookmarks : current.bookmarks,
                segments: incoming.segments.isEmpty ? current.segments : incoming.segments,
                dateAdded: incoming.dateAdded ?? current.dateAdded,
                lastPlayedDate: incoming.lastPlayedDate ?? current.lastPlayedDate,
                hasSegments: incoming.hasSegments || current.hasSegments,
                hasBookmarkPayload: incoming.hasBookmarkPayload || current.hasBookmarkPayload,
                isCompleted: incoming.isCompleted
            )
            Log.info("⌚ Merged remote update into local book; ch=\(merged.chapters.count) segs=\(merged.segments.count)")
            return AudiobookMergeResult(book: merged, isLocal: true)
        }

        // Remote mode: merge with existing or accept incoming
        let updatedBook: WatchAudiobook
        if let existing = existing, existing.id == incoming.id {
            updatedBook = WatchAudiobook(
                id: incoming.id,
                title: (incoming.title?.isEmpty == false ? incoming.title : existing.title),
                author: (incoming.author?.isEmpty == false ? incoming.author : existing.author),
                coverImageData: incoming.artwork ?? existing.artwork,
                duration: incoming.duration > 0 ? incoming.duration : existing.duration,
                chapters: incoming.chapters.isEmpty ? existing.chapters : incoming.chapters,
                bookmarks: incoming.hasBookmarkPayload ? incoming.bookmarks : existing.bookmarks,
                segments: incoming.segments.isEmpty ? existing.segments : incoming.segments,
                dateAdded: incoming.dateAdded ?? existing.dateAdded,
                lastPlayedDate: incoming.lastPlayedDate ?? existing.lastPlayedDate,
                hasBookmarkPayload: incoming.hasBookmarkPayload || existing.hasBookmarkPayload,
                isCompleted: incoming.isCompleted
            )
        } else {
            updatedBook = incoming
        }

        Log.info("⌚ Updated audiobook: title='\(updatedBook.title ?? "nil")' ch=\(updatedBook.chapters.count) bm=\(updatedBook.bookmarks.count)")

        return AudiobookMergeResult(book: updatedBook, isLocal: false)
    }
    
    // MARK: - Playback Control Methods
    
    func playPause() {
        recordUserInteraction()
        switch mode {
        case .local:
            if audioManager.isPlaying {
                audioManager.pause()
                pauseTimestamp = Date()
                // Capture the paused position in the local safety net right away.
                if let bookId = currentAudiobook?.id, audioManager.currentTime > 0 {
                    WatchAutoBookmarkStore.shared.upsert(position: audioManager.currentTime, for: bookId)
                    refreshRecentPositions()
                }
            } else if !audioManager.isPlaybackReady {
                infoMessage = "Still syncing—try again shortly"
                scheduleInfoClear()
            } else {
                if shouldRearmLocalSleepTimer() {
                    startLocalSleepTimer(minutes: localSleepTimerMinutes)
                }
                applyRewindIfNeeded()
                audioManager.play()
            }
        case .remote:
            lastUserActionDate = Date()

            if isPlaying {
                pauseTimestamp = Date()

                isPlaying = false
                anchorIsPlaying = false
                anchorTime = displayedTime
                anchorDate = Date()
                updateRemotePresentationState(isPlaying: false)
                updateDisplayTimerIfNeeded()
                beginRemotePlayIntent(false)
                sendMessage(makeRemoteTransportControlMessage(action: "pause"))
            } else {
                applyRewindIfNeeded()

                isPlaying = true
                anchorIsPlaying = true
                anchorTime = displayedTime
                anchorDate = Date()
                updateRemotePresentationState(isPlaying: true)
                updateDisplayTimerIfNeeded()
                beginRemotePlayIntent(true)
                sendMessage(makeRemoteTransportControlMessage(action: "play"))
            }
        }
    }
    
    func skipForward() {
        recordUserInteraction()
        // Clear pause timestamp on manual skip to prevent unwanted rewind
        if pauseTimestamp != nil {
            pauseTimestamp = nil
        }
        
        switch mode {
        case .local:
            audioManager.skipForward(skipForwardInterval)
            // Immediately reflect new time to avoid flicker
            let ct = audioManager.currentTime
            let d = audioManager.duration
            progress = d > 0 ? ct / d : 0
            formattedTime = formatTime(ct)
        case .remote:
            lastUserActionDate = Date()
            sendMessage(["action": "skipForward", "timestamp": Date().timeIntervalSince1970])
        }
    }

    func skipBackward() {
        recordUserInteraction()
        // Clear pause timestamp on manual skip to prevent unwanted rewind
        if pauseTimestamp != nil {
            pauseTimestamp = nil
        }

        switch mode {
        case .local:
            audioManager.skipBackward(skipBackwardInterval)
            // Immediately reflect new time to avoid flicker
            let ct = audioManager.currentTime
            let d = audioManager.duration
            progress = d > 0 ? ct / d : 0
            formattedTime = formatTime(ct)
        case .remote:
            lastUserActionDate = Date()
            sendMessage(["action": "skipBackward", "timestamp": Date().timeIntervalSince1970])
        }
    }
    
    func setPlaybackRate(_ rate: Float) {
        recordUserInteraction()
        switch mode {
        case .local: audioManager.setPlaybackRate(rate)
        case .remote: 
            if let s = session, s.isReachable {
                lastUserActionDate = Date()
                sendMessage(["action": "setPlaybackRate", "rate": rate])
            } else {
                infoMessage = "iPhone not reachable"
                offerLocalPlaybackFallbackIfAvailable(reason: "setPlaybackRate unavailable")
                scheduleInfoClear()
            }
        }
    }
    
    func seek(to time: Double) {
        recordUserInteraction()
        // Clear pause timestamp on manual seek to prevent unwanted rewind
        if pauseTimestamp != nil {
            pauseTimestamp = nil
        }
        
        switch mode {
        case .local:
            freezeLocalAutoBookmark()
            audioManager.seek(to: time)
        case .remote:
            if let s = session, s.isReachable {
                lastUserActionDate = Date()
                sendMessage(["action": "seek", "time": time, "timestamp": Date().timeIntervalSince1970])
            } else {
                infoMessage = "iPhone not reachable"
                offerLocalPlaybackFallbackIfAvailable(reason: "seek unavailable")
                scheduleInfoClear()
            }
        }
    }

    // MARK: - Sleep Timer Controls
    func currentLocalSleepContentId() -> UUID? {
        currentEpisode?.id ?? currentAudiobook?.id
    }

    func shouldRearmLocalSleepTimer() -> Bool {
        localSleepTimerArmed &&
        !sleepTimerActive &&
        localSleepTimerMinutes > 0 &&
        localSleepTimerArmedContentId == currentLocalSleepContentId()
    }

    func startLocalSleepTimer(minutes: Int) {
        clearLocalSleepTimer(resetSelection: false, restoreVolume: true)
        sleepTimerRemaining = Double(minutes * 60)
        sleepTimerActive = true
        localSleepTimerMinutes = minutes
        localSleepTimerArmed = true
        localSleepTimerArmedContentId = currentLocalSleepContentId()
        localSleepFadingOut = false
        localSleepFadeStartDate = nil

        localSleepTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.sleepTimerRemaining > 0 {
                    self.sleepTimerRemaining -= 1
                }

                if self.sleepTimerRemaining <= 0 {
                    self.handleLocalSleepTimerExpiration()
                } else if self.sleepTimerRemaining <= self.localSleepFadeDuration && !self.localSleepFadingOut {
                    self.beginLocalSleepFadeOut()
                }
            }
        }
    }

    func beginLocalSleepFadeOut() {
        guard sleepTimerActive, !localSleepFadingOut else { return }

        localSleepFadingOut = true
        localSleepFadeStartDate = Date()
        startLocalSleepFadeTimer()
        updateLocalSleepFadeOutVolume()
    }

    func startLocalSleepFadeTimer() {
        stopLocalSleepFadeTimer()
        localSleepFadeTimer = Timer.scheduledTimer(withTimeInterval: localSleepFadeTickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                guard self.sleepTimerActive, self.localSleepFadingOut else {
                    self.stopLocalSleepFadeTimer()
                    return
                }

                self.updateLocalSleepFadeOutVolume()
            }
        }
    }

    func stopLocalSleepFadeTimer() {
        localSleepFadeTimer?.invalidate()
        localSleepFadeTimer = nil
    }

    func updateLocalSleepFadeOutVolume() {
        guard localSleepFadingOut, let localSleepFadeStartDate else { return }

        let elapsed = Date().timeIntervalSince(localSleepFadeStartDate)
        let progress = max(0.0, min(1.0, elapsed / localSleepFadeDuration))
        let easedProgress = 1.0 - pow(1.0 - progress, 2.0)
        let targetVolume = 1.0 * (1.0 - easedProgress)
        let minimumVolume = 0.05
        let newVolume = max(minimumVolume, targetVolume)
        volume = newVolume
        audioManager.applyTemporaryVolume(newVolume)
    }

    func restoreLocalSleepVolume() {
        volume = 1.0
        audioManager.setVolume(1.0)
    }

    func clearLocalSleepTimer(resetSelection: Bool, restoreVolume: Bool) {
        localSleepTimer?.invalidate()
        localSleepTimer = nil
        stopLocalSleepFadeTimer()

        if restoreVolume && localSleepFadingOut {
            restoreLocalSleepVolume()
        }

        sleepTimerActive = false
        sleepTimerRemaining = 0
        localSleepFadingOut = false
        localSleepFadeStartDate = nil

        if resetSelection {
            localSleepTimerArmed = false
            localSleepTimerArmedContentId = nil
            localSleepTimerMinutes = 0
        }
    }

    func clearLocalSleepTimerForContentTransition(to newContentId: UUID?) {
        guard localSleepTimerArmed || sleepTimerActive else { return }
        guard localSleepTimerArmedContentId != newContentId else { return }

        clearLocalSleepTimer(resetSelection: true, restoreVolume: true)
    }

    func handleLocalSleepTimerExpiration() {
        localSleepTimer?.invalidate()
        localSleepTimer = nil
        stopLocalSleepFadeTimer()
        sleepTimerActive = false
        sleepTimerRemaining = 0
        localSleepFadingOut = false
        localSleepFadeStartDate = nil

        audioManager.pause()
        pauseTimestamp = nil

        let rewindTarget = max(0, audioManager.currentTime - localSleepExpiryRewindWindow)
        audioManager.seek(to: rewindTarget)
        restoreLocalSleepVolume()
    }

    func startSleepTimer(minutes: Int) {
        guard minutes > 0 else { return }
        recordUserInteraction()
        switch mode {
        case .local:
            startLocalSleepTimer(minutes: minutes)
        case .remote:
            if let s = session, s.isReachable {
                lastUserActionDate = Date()
                sendMessage(["action": "startSleepTimer", "minutes": minutes])
            } else {
                infoMessage = "iPhone not reachable"
                offerLocalPlaybackFallbackIfAvailable(reason: "startSleepTimer unavailable")
                scheduleInfoClear()
            }
        }
    }

    func stopSleepTimer() {
        recordUserInteraction()
        switch mode {
        case .local:
            clearLocalSleepTimer(resetSelection: true, restoreVolume: true)
        case .remote:
            if let s = session, s.isReachable {
                lastUserActionDate = Date()
                sendMessage(["action": "stopSleepTimer"])
            } else {
                infoMessage = "iPhone not reachable"
                offerLocalPlaybackFallbackIfAvailable(reason: "stopSleepTimer unavailable")
                scheduleInfoClear()
            }
        }
    }

    // MARK: - Chapters / Bookmarks Quick Actions
    func nextChapter() {
        recordUserInteraction()
        if mode == .remote {
            lastUserActionDate = Date()
            // Prioritize segments over chapters for proper audiobook navigation
            if let segs = currentAudiobook?.segments, !segs.isEmpty {
                sendMessage(["action": "nextSegment"])
            } else if let chapters = currentAudiobook?.chapters, !chapters.isEmpty {
                sendMessage(["action": "nextChapter"])
            } else {
                sendMessage(["action": "nextChapter"]) // fallback chunk on phone
            }
            return
        }

        let now: Double = {
            if mode == .local { return audioManager.currentTime }
            return max(0, min(1, progress)) * max(1, duration)
        }()

        // Prioritize segments over chapters for proper audiobook navigation
        if let segs = currentAudiobook?.segments, !segs.isEmpty {
            // If we have valid startTimes, use time-based selection; otherwise, jump by segment
            let hasValidStartTimes = segs.contains { $0.startTime > 0 }
            if hasValidStartTimes, let next = segs.sorted(by: { $0.startTime < $1.startTime }).first(where: { $0.startTime > now }) {
                seek(to: next.startTime)
            } else {
                audioManager.jumpToNextSegment()
            }
            return
        }

        // Fallback: chapter navigation when no segments available
        if let chapters = currentAudiobook?.chapters, !chapters.isEmpty {
            if let next = chapters.sorted(by: { $0.startTime < $1.startTime }).first(where: { $0.startTime > now }) {
                if let idx = chapters.firstIndex(where: { $0.id == next.id }) { currentChapterIndex = idx }
                seek(to: next.startTime)
                return
            } else {
                infoMessage = "End of chapters"
                scheduleInfoClear()
                return
            }
        }

        infoMessage = "No next target"
        scheduleInfoClear()
    }

    func previousChapter() {
        recordUserInteraction()
        if mode == .remote {
            lastUserActionDate = Date()
            // Prioritize segments over chapters for proper audiobook navigation
            if let segs = currentAudiobook?.segments, !segs.isEmpty {
                sendMessage(["action": "previousSegment"])
            } else if let chapters = currentAudiobook?.chapters, !chapters.isEmpty {
                sendMessage(["action": "previousChapter"])
            } else {
                sendMessage(["action": "previousChapter"]) // fallback chunk on phone
            }
            return
        }

        let now: Double = {
            if mode == .local { return audioManager.currentTime }
            return max(0, min(1, progress)) * max(1, duration)
        }()

        // Prioritize segments over chapters for proper audiobook navigation
        if let segs = currentAudiobook?.segments, !segs.isEmpty {
            let hasValidStartTimes = segs.contains { $0.startTime > 0 }
            if hasValidStartTimes, let prev = segs.sorted(by: { $0.startTime < $1.startTime }).last(where: { $0.startTime < now }) {
                seek(to: prev.startTime)
            } else {
                audioManager.jumpToPreviousSegment()
            }
            return
        }

        // Fallback: chapter navigation when no segments available
        if let chapters = currentAudiobook?.chapters, !chapters.isEmpty {
            let sortedChapters = chapters.sorted { $0.startTime < $1.startTime }
            if let prev = sortedChapters.last(where: { $0.startTime < now }) {
                if let idx = chapters.firstIndex(where: { $0.id == prev.id }) { currentChapterIndex = idx }
                seek(to: prev.startTime)
                return
            } else {
                infoMessage = "Start of chapters"
                scheduleInfoClear()
                return
            }
        }

        infoMessage = "No previous target"
        scheduleInfoClear()
    }

    func quickAddBookmark(currentTime: Double? = nil) {
        guard currentAudiobook?.id != nil else { return }
        let now: Double = currentTime ?? {
            if mode == .local { return audioManager.currentTime }
            return max(0, min(1, progress)) * max(1, duration)
        }()

        // Default title: current chapter title or timestamp
        var title: String
        if let chapter = currentAudiobook?.chapters
            .filter({ $0.startTime <= now })
            .max(by: { $0.startTime < $1.startTime }), !chapter.title.isEmpty {
            title = chapter.title
        } else {
            title = "Bookmark at \(formatTime(now))"
        }
        createBookmark(title: title, note: "", position: now)
    }

    // MARK: - Local Auto-Bookmarks (position safety net)

    /// Periodically updates the local rolling safety net during local playback. Throttled to
    /// ~5s so it doesn't write on every debounced time tick.
    private func updateLocalAutoBookmarkIfNeeded(_ currentTime: Double) {
        guard let bookId = currentAudiobook?.id, currentTime > 0 else { return }
        if lastAutoBookmarkUpdateTime >= 0,
           abs(currentTime - lastAutoBookmarkUpdateTime) < autoBookmarkUpdateInterval {
            return
        }
        lastAutoBookmarkUpdateTime = currentTime
        WatchAutoBookmarkStore.shared.upsert(position: currentTime, for: bookId)
        refreshRecentPositions()
    }

    /// Freezes the live auto-bookmark before a manual scrub so the pre-scrub position is recoverable.
    private func freezeLocalAutoBookmark() {
        guard mode == .local, let bookId = currentAudiobook?.id else { return }
        WatchAutoBookmarkStore.shared.freeze(for: bookId)
        lastAutoBookmarkUpdateTime = -1
        refreshRecentPositions()
    }

    /// Reloads `recentPositions` for the current audiobook from the local store.
    func refreshRecentPositions() {
        guard let bookId = currentAudiobook?.id else {
            recentPositions = []
            return
        }
        recentPositions = WatchAutoBookmarkStore.shared.autoBookmarks(for: bookId)
    }

    /// Deletes an auto-saved recovery position for the current audiobook.
    func deleteRecentPosition(_ bookmark: WatchBookmark) {
        guard let bookId = currentAudiobook?.id else { return }
        WatchAutoBookmarkStore.shared.delete(id: bookmark.id, for: bookId)
        lastAutoBookmarkUpdateTime = -1
        refreshRecentPositions()
    }

    func createBookmark(title: String, note: String, position: Double) {
        guard let audiobookId = currentAudiobook?.id else { return }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)

        let payload: [String: Any] = [
            "action": "createBookmark",
            "audiobookId": audiobookId.uuidString,
            "title": trimmedTitle,
            "note": trimmedNote,
            "position": position,
            "createdDate": Date().timeIntervalSince1970
        ]

        if let session = session, session.isReachable {
            sendMessage(payload)
            infoMessage = "Bookmark added"
            scheduleInfoClear()
            return
        }

        // Offline: append locally and queue for later sync.
        let localBookmark = WatchBookmark(title: trimmedTitle, note: trimmedNote, position: position)
        if let book = currentAudiobook {
            var newBookmarks = book.bookmarks
            newBookmarks.append(localBookmark)
            let updated = WatchAudiobook(
                id: book.id,
                title: book.title,
                author: book.author,
                coverImageData: book.artwork,
                duration: book.duration,
                chapters: book.chapters,
                bookmarks: newBookmarks,
                segments: book.segments,
                dateAdded: book.dateAdded,
                lastPlayedDate: book.lastPlayedDate,
                hasSegments: book.hasSegments,
                hasBookmarkPayload: true,
                isCompleted: book.isCompleted
            )
            currentAudiobook = updated
            persistWatchSnapshot(updated)
        } else {
            do {
                try WatchPersistenceManager.shared.appendBookmark(localBookmark, toBookId: audiobookId)
            } catch {
                Log.error("⌚ Failed to append bookmark to snapshot for \(audiobookId.uuidString): \(error.localizedDescription)")
            }
        }

        if let session {
            _ = session.transferUserInfo(payload)
        } else {
            enqueuePendingOp(payload)
        }
        infoMessage = "Bookmark added (queued)"
        scheduleInfoClear()
    }
    
    func loadAudiobook(_ audiobook: WatchAudiobook) {
        clearLocalSleepTimerForContentTransition(to: audiobook.id)
        currentEpisode = nil
        audioManager.onAudiobookCompleted = { [weak self] audiobookId, finalTime in
            self?.handleLocalAudiobookCompletion(audiobookId: audiobookId, finalTime: finalTime)
        }
        audioManager.onEpisodeCompleted = nil
        audioManager.onEpisodeMarkedPlayed = nil
        audioManager.onEpisodePositionUpdate = nil
        skipForwardInterval = 15.0
        skipBackwardInterval = 15.0

        currentAudiobook = audiobook
        // Reset the local safety-net tracking for the newly loaded book and surface its history.
        WatchAutoBookmarkStore.shared.resetLiveTracking(for: audiobook.id)
        lastAutoBookmarkUpdateTime = -1
        refreshRecentPositions()
        pruneSegmentManifestCache()
        let hasLocal = audioManager.hasLocalAudioFile(for: audiobook.id)
        let preferred = loadPreferredMode(for: audiobook.id)
        let resolved: PlaybackMode = (preferred == .local && hasLocal) ? .local : (hasLocal ? .local : .remote)
        
        if mode != resolved {
            // setMode will handle loading if switching to local
            setMode(resolved)
        } else if resolved == .local {
            // We're already in local mode, just load the new audiobook
            let startAt = lastRemoteTimeByBook[audiobook.id]
            audioManager.loadAudiobook(audiobook, startAt: startAt)
        }
    }

    // Note: No explicit deinit cleanup required. Timers use [weak self]
    // and are invalidated when switching modes. Removing deinit avoids
    // Swift concurrency complaints about calling actor-isolated methods
    // from a nonisolated context during teardown.

    // MARK: - Mode Management
    func registerManualModeSelection(_ mode: PlaybackMode) {
        switch mode {
        case .local:
            autoRemoteSuppressed = true
            autoRemoteSuppressedExpiry = nil
        case .remote:
            autoRemoteSuppressed = false
            autoRemoteSuppressedExpiry = nil
        }
    }

    func suppressAutoRemoteTemporarily(duration: TimeInterval = 6.0) {
        autoRemoteSuppressed = true
        autoRemoteSuppressedExpiry = Date().addingTimeInterval(duration)
    }

    func setMode(_ newMode: PlaybackMode) {
        guard mode != newMode else { return }
        #if DEBUG
        print("⌚ Switching mode: \(mode) → \(newMode)")
        #endif
        let previousMode = mode
        mode = newMode
        if newMode == .local { dropHeldTransport(revert: false, announce: false) }
        hasLoggedLocalTickSuppression = false
        if newMode == .local {
            localFilesAvailableOffline = false
        }

        if newMode == .local {
            clearPresentationStateForRemote()
        } else {
            clearPresentationStateForLocal()
        }
        
        // Update audio manager's local playback mode flag
        audioManager.isLocalPlaybackMode = (newMode == .local)

        if previousMode == .local, newMode != .local {
            // Leaving local playback: push the final local position to the phone so the
            // remote surface resumes where the watch actually was — symmetric to the
            // remote→local force-flush below (P3). Must run before pause() releases state.
            audioManager.flushPositionNow(reason: "leaveLocalMode")
        }

        // Manage MediaPlayer lifecycle based on mode change
        if newMode == .local {
            WatchMediaPlayerManager.shared.activate()
        } else {
            WatchMediaPlayerManager.shared.deactivate()
        }
        
        if let book = currentAudiobook {
            savePreferredMode(newMode, for: book.id)
            // Display timer lifecycle is managed centrally by updateDisplayTimerIfNeeded()
            updateDisplayTimerIfNeeded()

            if newMode == .local {
                // Flush the last known remote position unconditionally so Continue Listening
                // and local playback resume reflect where the iPhone was, even if the last
                // throttled write was >30s ago.
                if previousMode == .remote, let t = lastRemoteTimeByBook[book.id] {
                    throttledPersistRemotePosition(t, for: book.id, force: true)
                }

                // Only load the audiobook if we're actually switching modes
                // This prevents duplicate loads when called from loadAudiobook()
                if previousMode != .local {
                    let startAt = lastRemoteTimeByBook[book.id]
                    audioManager.loadAudiobook(book, startAt: startAt)
                }
                
                // Persist snapshot whenever we enter local mode with a known book
                persistWatchSnapshot(book)
            } else {
                // Leaving local mode: clear any local sleep timer
                clearLocalSleepTimer(resetSelection: true, restoreVolume: true)
                // Pause local audio when switching to remote
                if audioManager.isPlaying { audioManager.pause() }
            }
        }
    }

    func switchToLocalPlaybackIfAvailable() {
        guard mode == .remote, let book = currentAudiobook else { return }
        guard audioManager.hasLocalAudioFile(for: book.id) else { return }
        registerManualModeSelection(.local)
        setMode(.local)
    }

    func savePreferredMode(_ mode: PlaybackMode, for id: UUID) {
        UserDefaults.standard.set(mode.rawValue, forKey: "mode_\(id.uuidString)")
    }

    func loadPreferredMode(for id: UUID) -> PlaybackMode {
        if let raw = UserDefaults.standard.string(forKey: "mode_\(id.uuidString)"), let m = PlaybackMode(rawValue: raw) {
            return m
        }
        return .remote
    }

    // MARK: - Utilities
    func requestAudioTransfer() {
        guard let book = currentAudiobook else { return }
        guard let session = session, session.isReachable else {
            infoMessage = "iPhone not reachable"
            offerLocalPlaybackFallbackIfAvailable(reason: "requestAudioTransfer unavailable")
            scheduleInfoClear()
            return
        }
        let payload: [String: Any] = [
            "action": "requestAudioFile",
            "audiobookId": book.id.uuidString
        ]
        session.sendMessage(payload) { reply in
            Log.info("⌚ Audio transfer reply: \(Log.payloadSummary(reply))")
        } errorHandler: { [weak self] error in
            DispatchQueue.main.async {
                self?.infoMessage = "Sync failed: \(error.localizedDescription)"
                self?.scheduleInfoClear()
            }
        }
    }

    // MARK: - Local Files

}
