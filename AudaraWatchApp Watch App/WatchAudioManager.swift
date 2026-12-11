import Foundation
import AVFoundation
import Combine
import WatchConnectivity
import WatchKit

@MainActor
class WatchAudioManager: NSObject, ObservableObject {
    static let shared = WatchAudioManager()
    
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var playbackRate: Float = 1.0
    @Published var volume: Double = 1.0
    @Published var isLoading = false
    @Published var loadingProgress: Double = 0
    @Published var errorMessage: String?
    @Published var currentSegmentIndex: Int = 0
    @Published var totalSegments: Int = 1
    /// True once a player is actually loaded and playback can start. Distinct from
    /// `isLoading`: a load attempt can finish (isLoading -> false) without producing
    /// a player, e.g. when the segment at the resume position hasn't synced yet.
    @Published private(set) var isPlaybackReady = false
    /// True from the moment the user asks to play until the player is actually `.playing`
    /// (waiting for the headphones to connect, the route picker, or the item to buffer). The player
    /// UI shows a spinner instead of Play while this is set. It always clears: on reaching
    /// `.playing`, on pause/unload/failure, or after `startingTimeout`.
    @Published private(set) var isStartingPlayback = false

    private var queuePlayer: AVQueuePlayer? {
        didSet { isPlaybackReady = queuePlayer != nil }
    }
    private var currentAudiobook: WatchAudiobook?
    private var audioSegments: [WatchAudioSegment] = []
    private var loadGeneration = 0
    private var segmentItems: [AVPlayerItem] = []
    private var segmentItemGlobalIndices: [Int] = []
    private var queuedSegmentIndices: Set<Int> = []
    private var timeObserver: Any?
    private var hasReportedPlaybackCompletion = false
    // Tokens for block-based NotificationCenter observers tied to AVPlayerItems
    private var playerItemObserverTokens: [NSObjectProtocol] = []
    private var audioSessionObserverTokens: [NSObjectProtocol] = []

    // MARK: Playback intent ("the user wants audio")
    // Set by episode autoplay and play(); cleared by pause(), completion, unload and giving up.
    private var playbackIntent = false
    /// True once the player reported `.playing` since the last start request. `isStartingPlayback`
    /// is `playbackIntent && !hasReachedPlayingSinceStart`, so a system pause mid-playback
    /// (interruption, route loss) shows the normal paused look, not a spinner.
    private var hasReachedPlayingSinceStart = false
    private var startingTimeoutTask: Task<Void, Never>?
    let startingTimeout: TimeInterval = 15
    private var startingTimeoutExtensions = 0
    private let maxStartingTimeoutExtensions = 3
    /// Send the same `updatePlaybackState` message `play()` sends once the first `.playing` arrives
    /// after a start request, so the phone learns about the takeover (episodes only).
    private var notifyPhoneOnNextPlaying = false
    /// Set before `loadAudiobook` to the audiobook that should start playing once the queue player is
    /// ready (the Play tap that triggered the load was already given). Consumed by the next load of
    /// any audiobook: it starts only that one, so it cannot leak to an unrelated later load.
    var autoplayAfterNextLoadID: UUID?
    /// `play()` announces the start to the phone right after the player is asked to start.
    private var sendStartMessageOnStart = false
    /// watchOS long-form policy: the session is activated asynchronously (route picker) before play.
    private var usesDeferredSessionActivation = false
    private var pendingActivationToken: Int?
    private var activationCounter = 0
    /// Shown to the user (via the view model) when a start fails or gives up. Short, no technical detail.
    var onUserMessage: ((String) -> Void)?

    // MARK: Episode item recovery
    private var currentEpisodeFileURL: URL?
    private var lastGoodEpisodePosition: Double = 0
    private var episodeRecoveryAttempts = 0
    private var recoveryStartPosition: Double = 0
    let maxEpisodeRecoveryAttempts = 3
    private var episodeItemStatusObservation: NSKeyValueObservation?
    private var failureHandledItem: AVPlayerItem?
    /// The item built for the current episode. AVQueuePlayer drops an item that fails, so
    /// `queuePlayer.currentItem` cannot be used to tell whether a failure report is for this episode.
    private var currentEpisodeItem: AVPlayerItem?

    // Audio session & interruption handling
    private var isSessionActive: Bool = false
    private var wasPlayingBeforeInterruption: Bool = false
    private var isResumingAfterInterruption: Bool = false
    private var timeControlStatusObservation: NSKeyValueObservation?
    private var isObservingPlayerStatus = false
    private(set) var audioSessionObserversRegistered = false
    
    // Volume observation for external volume changes (AirPods, system)
    private var volumeObserver: NSKeyValueObservation?
    private var lastVolumeChangeTime: Date = Date()
    private let volumeChangeDebounce: TimeInterval = 0.1
    
    // MARK: - Outbound messaging bridge
    // Set by WatchViewModel so AudioManager can notify iPhone without creating a new view model
    var messageHandler: (([String: Any]) -> Void)?

    // Called when episode playback completes (set by WatchViewModel)
    var onEpisodeCompleted: ((UUID, Double) -> Void)?
    // Called when audiobook playback completes (set by WatchViewModel)
    var onAudiobookCompleted: ((UUID, Double) -> Void)?
    // Called once when episode crosses 95% threshold (set by WatchViewModel)
    var onEpisodeMarkedPlayed: ((UUID, Double) -> Void)?
    // Called periodically during episode playback so WatchViewModel can sync position back to iPhone.
    var onEpisodePositionUpdate: ((UUID, Double) -> Void)?

    // Tracks the currently playing episode (nil when playing an audiobook)
    private var currentEpisode: WatchEpisode? = nil

    // MARK: Ad skipping (PP-3)
    /// The most recent automatic skip, for the "Ad skipped · Undo" overlay; clears itself.
    @Published private(set) var adSkipEvent: AdSkipEvent?
    private var adSkip = AdSkipController()
    private var adSkipSeekInProgress = false
    private(set) var replacedFileGuard = WatchAdSkipWiring.ReplacedFileGuard()
    private var adSkipEventClearTask: Task<Void, Never>?
    /// Where this episode's ranges come from (a seam for tests).
    var adRangeStore = WatchAdRangeStore()
    private var lastEpisodePositionSyncTime: Double = 0
    private let episodePositionSyncInterval: Double = 15.0
    private let episodePlayedThreshold: Double = 0.95
    private var hasMarkedEpisodePlayed = false
    private var lastAudiobookPositionSyncTime: Double = 0
    private let audiobookPositionSyncInterval: Double = 15.0
    private var lastNowPlayingEmissionWallClock: TimeInterval = 0
    private var lastNowPlayingEmissionSecond: Int?
    private let nowPlayingPeriodicUpdateInterval: TimeInterval = 2.0

    nonisolated var recommendedSkipForwardInterval: Double {
        15.0
    }

    nonisolated var recommendedSkipBackwardInterval: Double {
        15.0
    }

    nonisolated static func queueOffset(forGlobalSegmentIndex startIndex: Int, queuedGlobalIndices: [Int]) -> Int? {
        queuedGlobalIndices.firstIndex(of: startIndex)
    }

    nonisolated static func hasAuthoritativeStartTimes(_ segments: [WatchAudioSegment]) -> Bool {
        guard !segments.isEmpty else { return false }

        var previousStart: Double?
        var hasPositiveStart = false
        for segment in segments {
            let start = segment.startTime
            guard start.isFinite, start >= 0 else { return false }
            if let previousStart, start <= previousStart {
                return false
            }
            hasPositiveStart = hasPositiveStart || start > 0
            previousStart = start
        }

        return hasPositiveStart
    }

    nonisolated static func timelineDuration(for segments: [WatchAudioSegment], audiobookDuration: Double) -> Double {
        if hasAuthoritativeStartTimes(segments) {
            if audiobookDuration.isFinite, audiobookDuration > 0 {
                return audiobookDuration
            }
            if let last = segments.last {
                return max(0, last.startTime + max(0, last.duration))
            }
        }

        let segmentSum = segments.reduce(0) { $0 + max(0, $1.duration) }
        if segmentSum > 0 {
            return segmentSum
        }
        return audiobookDuration.isFinite && audiobookDuration > 0 ? audiobookDuration : 0
    }

    nonisolated static func absoluteTime(
        from playerTime: Double,
        currentSegmentIndex: Int,
        segments: [WatchAudioSegment],
        audiobookDuration: Double
    ) -> Double {
        guard segments.indices.contains(currentSegmentIndex) else {
            return playerTime.isFinite ? max(0, playerTime) : 0
        }

        let safePlayerTime = playerTime.isFinite ? max(0, playerTime) : 0
        if hasAuthoritativeStartTimes(segments) {
            let absoluteTime = segments[currentSegmentIndex].startTime + safePlayerTime
            let timelineDuration = timelineDuration(for: segments, audiobookDuration: audiobookDuration)
            return timelineDuration > 0 ? min(absoluteTime, timelineDuration) : absoluteTime
        }

        let startTime = startTimeForSegment(
            at: currentSegmentIndex,
            segments: segments,
            audiobookDuration: audiobookDuration
        )
        return startTime + safePlayerTime
    }

    nonisolated static func segmentForTime(
        _ time: Double,
        segments: [WatchAudioSegment],
        audiobookDuration: Double
    ) -> (index: Int, offsetInSegment: Double) {
        guard !segments.isEmpty else { return (0, time) }

        let targetTime = time.isFinite ? max(0, time) : 0
        if hasAuthoritativeStartTimes(segments) {
            for index in segments.indices {
                let segment = segments[index]
                let start = segment.startTime
                let end: Double = {
                    if index + 1 < segments.count {
                        return max(start, segments[index + 1].startTime)
                    }
                    if audiobookDuration.isFinite, audiobookDuration > start {
                        return audiobookDuration
                    }
                    return start + max(0, segment.duration)
                }()

                if targetTime < start {
                    return (index, 0)
                }
                if targetTime >= start && targetTime < end {
                    return (index, max(0, targetTime - start))
                }
            }

            let lastIndex = segments.count - 1
            let lastStart = segments[lastIndex].startTime
            let maxOffset = max(0, segments[lastIndex].duration)
            return (lastIndex, max(0, min(targetTime - lastStart, maxOffset)))
        }

        var accumulatedTime: Double = 0
        let fallbackPerSegment: Double = {
            guard audiobookDuration.isFinite, audiobookDuration > 0 else { return 0 }
            return audiobookDuration / Double(segments.count)
        }()

        for (index, segment) in segments.enumerated() {
            let segDur = segment.duration > 0 ? segment.duration : fallbackPerSegment
            let segmentEndTime = accumulatedTime + segDur

            if targetTime < segmentEndTime {
                return (index, max(0, targetTime - accumulatedTime))
            }

            accumulatedTime = segmentEndTime
        }

        return (segments.count - 1, 0)
    }

    nonisolated static func startTimeForSegment(
        at targetIndex: Int,
        segments: [WatchAudioSegment],
        audiobookDuration: Double
    ) -> Double {
        guard segments.indices.contains(targetIndex) else { return 0 }

        if hasAuthoritativeStartTimes(segments) {
            return segments[targetIndex].startTime
        }

        var accumulatedTime: Double = 0
        let fallbackPerSegment: Double = {
            guard audiobookDuration.isFinite, audiobookDuration > 0 else { return 0 }
            return audiobookDuration / Double(segments.count)
        }()

        for index in 0..<targetIndex {
            let segment = segments[index]
            accumulatedTime += segment.duration > 0 ? segment.duration : fallbackPerSegment
        }

        return accumulatedTime
    }

    /// Result of comparing a local segment file's recorded identity against the manifest's
    /// expectation. Distinguishes an affirmative mismatch (safe to purge/reject) from a file
    /// that simply never had identity recorded — e.g. ingested before segmentId/checksum
    /// tracking existed, or checksum verification was never enabled (see H1). Grandfathered
    /// files match on size alone and must not be purged or rejected for playback on that basis.
    enum SegmentIdentityCheckResult: Equatable {
        case matches
        case grandfatheredNoIdentity
        case mismatch(reason: String)

        /// True for `.matches` and `.grandfatheredNoIdentity` — i.e. the file is usable.
        var isUsable: Bool {
            switch self {
            case .matches, .grandfatheredNoIdentity: return true
            case .mismatch: return false
            }
        }
    }

    nonisolated static func segmentIdentityCheck(
        expected segment: WatchAudioSegment,
        actualSegmentId: String?,
        actualChecksum: String?,
        actualFileSize: Int64?
    ) -> SegmentIdentityCheckResult {
        if segment.fileSize > 0,
           let actualFileSize,
           actualFileSize > 0,
           actualFileSize != segment.fileSize {
            return .mismatch(reason: "size mismatch expected=\(segment.fileSize) actual=\(actualFileSize)")
        }

        // The manifest itself carries no id for this segment (e.g. reconstructed from files
        // that predate identity tracking). Size already matched above, so there is nothing
        // further to check — treat it as usable rather than inventing a comparison.
        guard segment.hasKnownID else { return .grandfatheredNoIdentity }

        let expectedSegmentId = segment.id.uuidString
        guard let actualSegmentId = actualSegmentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !actualSegmentId.isEmpty else {
            // No segmentId was ever recorded for this file (legacy ingest, or pre-dates
            // identity tracking) — size already matched (or wasn't checkable) above, so
            // grandfather it rather than treating absence as an affirmative mismatch.
            return .grandfatheredNoIdentity
        }

        if actualSegmentId != expectedSegmentId {
            return .mismatch(reason: "segmentId mismatch expected=\(expectedSegmentId) actual=\(actualSegmentId)")
        }

        if let expectedChecksum = segment.checksum?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expectedChecksum.isEmpty {
            guard let actualChecksum = actualChecksum?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !actualChecksum.isEmpty else {
                // segmentId matched but checksum was never recorded (e.g. verification
                // disabled) — grandfather rather than reject.
                return .grandfatheredNoIdentity
            }

            if actualChecksum.lowercased() != expectedChecksum.lowercased() {
                return .mismatch(reason: "checksum mismatch expected=\(expectedChecksum.prefix(12)) actual=\(actualChecksum.prefix(12))")
            }
        }

        return .matches
    }
    
    // Set by WatchViewModel to indicate current playback mode
    var isLocalPlaybackMode: Bool = false

    // MARK: - Local file presence cache
    // Populated lazily on first query; avoids repeated contentsOfDirectory on main thread.
    // Invalidated explicitly whenever files are added or removed.
    private var localAudiobookFileCache: Set<UUID>? = nil
    private var localEpisodeFileCache: Set<UUID>? = nil

    /// Rebuild the audiobook segment cache by scanning Documents once.
    private func rebuildAudiobookFileCache() -> Set<UUID> {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let files = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) else {
            return []
        }
        var ids = Set<UUID>()
        for url in files where url.pathExtension.lowercased() == "m4a" {
            let name = url.deletingPathExtension().lastPathComponent
            // Segment files: "<uuid>_segment_<n>"
            if let range = name.range(of: "_segment_") {
                let uuidString = String(name[name.startIndex..<range.lowerBound])
                if let id = UUID(uuidString: uuidString) { ids.insert(id) }
            }
            // Monolithic (legacy) files: "<uuid>"
            else if let id = UUID(uuidString: name) { ids.insert(id) }
        }
        return ids
    }

    /// Rebuild the episode file cache by scanning Documents once.
    private func rebuildEpisodeFileCache() -> Set<UUID> {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let files = try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) else {
            return []
        }
        var ids = Set<UUID>()
        for url in files {
            let name = url.deletingPathExtension().lastPathComponent
            // Episode files: "episode_<uuid>" (any extension)
            if name.hasPrefix("episode_") {
                let uuidString = String(name.dropFirst("episode_".count))
                if let id = UUID(uuidString: uuidString) { ids.insert(id) }
            }
        }
        return ids
    }

    /// Invalidate the audiobook cache for a specific ID (or all, if nil).
    func invalidateAudiobookFileCache(for id: UUID? = nil) {
        if let id = id {
            localAudiobookFileCache?.remove(id)
        } else {
            localAudiobookFileCache = nil
        }
    }

    /// Invalidate the episode cache for a specific ID (or all, if nil).
    func invalidateEpisodeFileCache(for id: UUID? = nil) {
        if let id = id {
            localEpisodeFileCache?.remove(id)
        } else {
            localEpisodeFileCache = nil
        }
    }

    /// Mark an audiobook ID as present in the cache (called after a successful ingest).
    func markAudiobookFilePresent(_ id: UUID) {
        localAudiobookFileCache?.insert(id)
        // If cache hasn't been built yet, leave it nil so it rebuilds lazily.
    }

    /// Mark an episode ID as present in the cache (called after a successful ingest).
    func markEpisodeFilePresent(_ id: UUID) {
        localEpisodeFileCache?.insert(id)
    }
    
    private func notifyPhone(_ message: [String: Any]) {
        messageHandler?(message)
#if DEBUG
        let action = message["action"] as? String ?? "unknown"
        Log.debug("⌚ Outbound watch message delivered to handler: \(action)")
#endif
    }

    // MARK: - MediaPlayer Integration

    private func postStateUpdateNotification() {
        var userInfo: [String: Any] = [
            "isPlaying": self.isPlaying,
            "currentTime": self.currentTime,
            "duration": self.duration,
            "playbackRate": self.playbackRate
        ]

        if let episode = currentEpisode {
            userInfo["episode"] = episode
            userInfo["isEpisode"] = true
        } else if let audiobook = currentAudiobook {
            userInfo["audiobook"] = audiobook
            userInfo["isEpisode"] = false
        } else {
            return
        }

        NotificationCenter.default.post(
            name: .watchAudioPlayerStateChanged,
            object: nil,
            userInfo: userInfo
        )

        if self.currentTime.isFinite {
            lastNowPlayingEmissionSecond = Int(self.currentTime.rounded(.down))
        } else {
            lastNowPlayingEmissionSecond = nil
        }
        lastNowPlayingEmissionWallClock = Date().timeIntervalSince1970

        Log.debug("⌚️ Posted state update notification for Now Playing")
    }

    private func emitNowPlayingIfNeeded(elapsed: Double, force: Bool = false) {
        if force {
            postStateUpdateNotification()
            return
        }

        guard elapsed.isFinite else { return }

        let elapsedSecond = Int(elapsed.rounded(.down))
        let now = Date().timeIntervalSince1970

        if let lastSecond = lastNowPlayingEmissionSecond, elapsedSecond == lastSecond {
            return
        }

        guard now - lastNowPlayingEmissionWallClock >= nowPlayingPeriodicUpdateInterval else {
            return
        }

        postStateUpdateNotification()
    }

    private func playerIsActivelyPlaying(_ player: AVQueuePlayer? = nil) -> Bool {
        guard let player = player ?? queuePlayer else { return false }

        if player.timeControlStatus == .playing {
            return true
        }

        return player.rate > 0
    }

    @discardableResult
    private func syncPlaybackStateFromPlayer(forceNowPlaying: Bool = false, reason: String) -> Bool {
        let actualIsPlaying = playerIsActivelyPlaying()
        if isPlaying != actualIsPlaying {
            Log.audio("⌚ Playback state sync (\(reason)): \(isPlaying) -> \(actualIsPlaying)")
        }
        isPlaying = actualIsPlaying

        if forceNowPlaying {
            emitNowPlayingIfNeeded(elapsed: currentTime, force: true)
        }

        return actualIsPlaying
    }

    @discardableResult
    private func startPlaybackAndSyncState(reason: String, confirmAfter delay: TimeInterval? = nil) -> Bool {
        guard let player = queuePlayer else {
            Log.error("⌚ Cannot start playback (\(reason)): no queue player")
            syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "\(reason)-no-player")
            return false
        }

        player.defaultRate = playbackRate
        player.play()
        let startedImmediately = syncPlaybackStateFromPlayer(forceNowPlaying: delay == nil, reason: "\(reason)-immediate")

        guard let delay else {
            return startedImmediately
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let resumed = self.syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "\(reason)-confirm")
            if resumed {
                Log.audio("⌚ Playback confirmed after \(reason)")
            } else {
                Log.audio("⌚ Playback did not resume after \(reason)")
            }
        }

        return startedImmediately
    }

    // MARK: - Starting state, session activation and diagnostics

    /// One-line description of the real player state for the diagnostic log: time-control status,
    /// the reason it is waiting, item status/error and the output route (port types only, no names).
    private func playerStateSummary(_ player: AVQueuePlayer? = nil) -> String {
        guard let player = player ?? queuePlayer else { return "player=nil intent=\(playbackIntent)" }
        let control: String
        switch player.timeControlStatus {
        case .paused: control = "paused"
        case .waitingToPlayAtSpecifiedRate: control = "waiting"
        case .playing: control = "playing"
        @unknown default: control = "unknown"
        }
        let reason = player.reasonForWaitingToPlay?.rawValue ?? "none"
        let itemStatus: String
        var itemError = "none"
        if let item = player.currentItem {
            switch item.status {
            case .unknown: itemStatus = "unknown"
            case .readyToPlay: itemStatus = "ready"
            case .failed: itemStatus = "failed"
            @unknown default: itemStatus = "other"
            }
            if let error = item.error as NSError? {
                itemError = "\(error.domain)/\(error.code) \(error.localizedDescription)"
            }
        } else {
            itemStatus = "noItem"
        }
        return "timeControl=\(control) waitingReason=\(reason) item=\(itemStatus) itemError=\(itemError) " +
            "route=[\(Self.outputPortTypes())] intent=\(playbackIntent) starting=\(isStartingPlayback)"
    }

    private static func outputPortTypes() -> String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
    }

    /// An output other than the built-in speaker (headphones, Bluetooth, AirPlay). Used before resuming
    /// by itself after a failure, so audio never starts on the speaker just because headphones dropped.
    nonisolated static func hasNonSpeakerOutput(_ ports: [AVAudioSession.Port]) -> Bool {
        ports.contains { $0 != .builtInSpeaker }
    }

    private func refreshStartingState() {
        let starting = playbackIntent && !hasReachedPlayingSinceStart
        if isStartingPlayback != starting {
            isStartingPlayback = starting
        }
    }

    /// Clears "user wants playback" and everything hanging off it (spinner, timeout, pending activation).
    private func clearPlaybackIntent(reason: String) {
        if playbackIntent || isStartingPlayback {
            Log.audio("⌚ Playback intent cleared (\(reason))")
        }
        playbackIntent = false
        hasReachedPlayingSinceStart = false
        notifyPhoneOnNextPlaying = false
        sendStartMessageOnStart = false
        pendingActivationToken = nil
        startingTimeoutTask?.cancel()
        startingTimeoutTask = nil
        refreshStartingState()
    }

    private func startStartingTimeout() {
        startingTimeoutTask?.cancel()
        startingTimeoutTask = Task { @MainActor [weak self] in
            guard let timeout = self?.startingTimeout else { return }
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.handleStartingTimeout()
        }
    }

    /// The player never reached `.playing`: fall back to the ordinary paused look so the UI cannot stay
    /// stuck on the spinner, and say so in the log.
    private func handleStartingTimeout() {
        guard isStartingPlayback else { return }
        // The system's headphone picker may be on screen (activation pending). Give the user time to
        // choose instead of cancelling under them; bounded so the spinner still always clears.
        if pendingActivationToken != nil, startingTimeoutExtensions < maxStartingTimeoutExtensions {
            startingTimeoutExtensions += 1
            Log.audio("⌚ Playback start still waiting for session activation; extending (\(startingTimeoutExtensions)/\(maxStartingTimeoutExtensions))")
            startStartingTimeout()
            return
        }
        Log.error("⌚ Playback did not start within \(Int(startingTimeout))s; giving up. \(playerStateSummary())")
        let player = queuePlayer
        clearPlaybackIntent(reason: "start-timeout")
        player?.pause()
        syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "start-timeout")
        if isSessionActive { setSession(active: false) }
        notifyPhone(playbackStateMessage(isPlaying: false))
        onUserMessage?("Couldn't start playback")
    }

    /// Records a user-initiated start (episode autoplay or play()) and begins it. Also the entry point
    /// for retries; `sendStartMessage` makes `play()` announce itself to the phone once the player has
    /// been asked to start.
    private func requestPlaybackStart(reason: String, sendStartMessage: Bool) {
        playbackIntent = true
        hasReachedPlayingSinceStart = (queuePlayer?.timeControlStatus == .playing)
        sendStartMessageOnStart = sendStartMessage
        notifyPhoneOnNextPlaying = currentEpisode != nil && !hasReachedPlayingSinceStart
        if hasReachedPlayingSinceStart {
            startingTimeoutTask?.cancel()
            startingTimeoutTask = nil
        } else {
            startingTimeoutExtensions = 0
            startStartingTimeout()
        }
        refreshStartingState()
        startPlaybackWhenSessionReady(reason: reason)
    }

    /// Activates the audio session if needed, then asks the player to play.
    /// - watchOS long-form policy: `activate(options:completionHandler:)` is awaited first (it connects
    ///   headphones or presents the route picker). A pause (or timeout) arriving while it is pending wins:
    ///   the token is invalidated and a late success only releases the session again.
    /// - Otherwise (policy unavailable): the previous synchronous `setActive(true)` path.
    private func startPlaybackWhenSessionReady(reason: String) {
        guard queuePlayer != nil else {
            Log.error("⌚ Cannot start playback (\(reason)): no queue player")
            clearPlaybackIntent(reason: "no-player")
            return
        }

        if !usesDeferredSessionActivation || isSessionActive {
            if !isSessionActive { setSession(active: true) }
            startPlayerNow(reason: reason)
            return
        }

        guard pendingActivationToken == nil else {
            Log.audio("⌚ Session activation already pending; not starting another (\(reason))")
            return
        }
        activationCounter += 1
        let token = activationCounter
        pendingActivationToken = token
        Log.audio("⌚ Activating audio session before playback (\(reason)); route=[\(Self.outputPortTypes())]")
        Task { @MainActor [weak self] in
            var failure: Error?
            #if os(watchOS)
            do {
                try await AudioSessionHelper.activateLongFormSession()
            } catch {
                failure = error
            }
            #endif
            self?.finishSessionActivation(token: token, reason: reason, error: failure)
        }
    }

    private func finishSessionActivation(token: Int, reason: String, error: Error?) {
        guard pendingActivationToken == token else {
            // Paused / timed out / unloaded while activation was pending.
            Log.audio("⌚ Session activation finished after the start was cancelled (\(reason), error=\(error?.localizedDescription ?? "none"))")
            if error == nil, pendingActivationToken == nil, !playbackIntent {
                setSession(active: false)
            }
            return
        }
        pendingActivationToken = nil

        if let error {
            Log.error("⌚ Audio session activation failed (\(reason)): \(error.localizedDescription)")
            clearPlaybackIntent(reason: "activation-failed")
            syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "activation-failed")
            onUserMessage?("Connect headphones to play")
            return
        }

        isSessionActive = true
        startPlayerNow(reason: reason)
    }

    /// Asks the player to play and, for `play()`, tells the phone.
    private func startPlayerNow(reason: String) {
        let started = startPlaybackAndSyncState(reason: reason)
        if sendStartMessageOnStart {
            sendStartMessageOnStart = false
            notifyPhone(playbackStateMessage(isPlaying: started))
        }
        Log.audio("⌚ Playback start requested (\(reason)): \(playerStateSummary())")
    }

    private func playbackStateMessage(isPlaying: Bool) -> [String: Any] {
        var message: [String: Any] = [
            "action": "updatePlaybackState",
            "isPlaying": isPlaying,
            "currentTime": currentTime,
            "timestamp": Date().timeIntervalSince1970
        ]
        if let audiobookId = currentAudiobook?.id {
            message["audiobookId"] = audiobookId.uuidString
        }
        if let episodeId = currentEpisode?.id {
            message["episodeId"] = episodeId.uuidString
            message["contentType"] = "podcastEpisode"
        }
        return message
    }

    /// While a start is pending, a newly connected output (AirPods that were not connected yet) is the
    /// moment playback can finally begin; ask the player again instead of waiting for another tap.
    private func retryStartAfterNewRouteIfNeeded(route: String) {
        guard isStartingPlayback, queuePlayer != nil else { return }
        Log.audio("⌚ New output while playback is starting; retrying play (\(route)). \(playerStateSummary())")
        startPlaybackWhenSessionReady(reason: "route-change-retry")
    }

    /// Called on every timeControlStatus change (main actor).
    private func handleTimeControlStatusChange(of player: AVQueuePlayer) {
        guard player === queuePlayer else { return }
        Log.audio("⌚ Player state: \(playerStateSummary(player))")
        guard player.timeControlStatus == .playing else { return }

        hasReachedPlayingSinceStart = true
        startingTimeoutTask?.cancel()
        startingTimeoutTask = nil
        refreshStartingState()
        if notifyPhoneOnNextPlaying {
            notifyPhoneOnNextPlaying = false
            notifyPhone(playbackStateMessage(isPlaying: true))
        }
    }

    static func shouldAutoResumeAfterInterruption(
        wasPlayingBeforeInterruption: Bool,
        interruptionOptionsValue: UInt?
    ) -> Bool {
        guard wasPlayingBeforeInterruption else { return false }

        guard let interruptionOptionsValue else {
            // watchOS notification sounds often omit the key for brief interruptions.
            return true
        }

        let options = AVAudioSession.InterruptionOptions(rawValue: interruptionOptionsValue)
        return options.contains(.shouldResume)
    }

    /// Retries session reactivation and playback resume after an interruption ends.
    /// AVAudioSession.setActive(true) can fail if the system hasn't fully released
    /// the session yet (common on watchOS with notification sounds), so we retry
    /// with backoff. The `isResumingAfterInterruption` flag is cleared at every exit.
    private func resumeAfterInterruptionWithRetry(remainingAttempts: Int) {
        guard let player = queuePlayer else {
            Log.error("⌚ Cannot resume after interruption: no queue player")
            isResumingAfterInterruption = false
            syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "interruption-resume-no-player")
            return
        }

        let activated = setSession(active: true)
        guard activated else {
            guard remainingAttempts > 1 else {
                Log.error("⌚ Failed to resume after interruption: session activation failed, retries exhausted")
                isResumingAfterInterruption = false
                syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "interruption-resume-exhausted")
                return
            }
            let delay: TimeInterval = remainingAttempts == 3 ? 0.1 : 0.3
            Log.audio("⌚ Session activation failed, retrying in \(delay)s (\(remainingAttempts - 1) attempts left)")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.resumeAfterInterruptionWithRetry(remainingAttempts: remainingAttempts - 1)
            }
            return
        }

        // Session is active and player exists — resume playback. This stays on the synchronous
        // setActive path on purpose: it runs in the background right after an interruption, where a
        // route picker could not be shown. (Long-form sessions may need a real Watch check here.)
        playbackIntent = true
        hasReachedPlayingSinceStart = true
        refreshStartingState()
        isPlaying = true
        player.defaultRate = playbackRate
        player.play()
        emitNowPlayingIfNeeded(elapsed: currentTime, force: true)
        // KVO observer on timeControlStatus will confirm or correct isPlaying

        isResumingAfterInterruption = false
    }

    override init() {
        super.init()
        setupAudioSession()
    }
    
    private func setupAudioSession() {
        do {
            // watchOS: long-form policy; the session is activated per user-initiated start
            // (`startPlaybackWhenSessionReady`). If the policy cannot be set, the helper falls back to
            // the previous configuration and activates immediately.
            let result = try AudioSessionHelper.setupAudiobookSession(allowsLongForm: true, allowsAirPlay: false)
            usesDeferredSessionActivation = (result == .longFormPendingActivation)
            isSessionActive = !usesDeferredSessionActivation
            registerAudioSessionObserversIfNeeded()
            setupVolumeObservation()
        } catch {
            Log.error("Audio session setup failed: \(error.localizedDescription)")
            isSessionActive = false
        }
    }
    
    private func setupVolumeObservation() {
        // Clean up any existing observer
        volumeObserver?.invalidate()
        volumeObserver = nil
        
        Log.info("🔊 Setting up Watch volume observation for external changes")
    }
    
    private func setupPlayerVolumeObservation() {
        guard let player = queuePlayer else { return }
        
        volumeObserver?.invalidate()
        volumeObserver = player.observe(\.volume, options: [.new, .old]) { [weak self] player, change in
            guard let self = self else { return }
            let newVolume = Double(player.volume)
            let oldVolume = change.oldValue.map(Double.init) ?? self.volume
            
            let now = Date()
            guard now.timeIntervalSince(self.lastVolumeChangeTime) > self.volumeChangeDebounce else {
                return
            }
            self.lastVolumeChangeTime = now
            
            let difference = abs(newVolume - oldVolume)
            guard difference > 0.01 else { return }
            
            DispatchQueue.main.async {
                let clamped = max(0.0, min(1.0, newVolume))
                if abs(self.volume - clamped) > 0.001 {
                    self.volume = clamped
                    Log.info("🔄 Watch player volume changed externally: \(String(format: "%.2f", clamped))")
                }
            }
        }
    }
    
    private var initialStartPosition: Double? = nil

    func loadAudiobook(_ audiobook: WatchAudiobook, startAt: Double? = nil) {
        // If provided, remember a desired initial seek position for this load cycle
        self.initialStartPosition = startAt
        self.hasReportedPlaybackCompletion = false
        self.lastAudiobookPositionSyncTime = 0
        currentAudiobook = audiobook
        applyStoredPlaybackRate()
        errorMessage = nil
        isLoading = true
        
        // Segments-only policy: always load segmented playback
        loadSegmentedAudiobook(audiobook)
    }
    
    private func loadSegmentedAudiobook(_ audiobook: WatchAudiobook) {
        audioSegments = audiobook.segments.sorted { $0.segmentIndex < $1.segmentIndex }
        totalSegments = audioSegments.count
        currentSegmentIndex = 0

        duration = Self.timelineDuration(for: audioSegments, audiobookDuration: audiobook.duration)

        // Increment generation so any in-flight background load from a prior call is discarded.
        loadGeneration += 1
        let generation = loadGeneration

        // Snapshot on main thread before dispatching to avoid data race on audioSegments
        let segmentsSnapshot = self.audioSegments

        // Perform blocking file IO on a background thread
        DispatchQueue.global(qos: .userInitiated).async {
            let availableSegments = segmentsSnapshot.filter { self.hasLocalSegmentFile(for: audiobook.id, segment: $0) }
            Log.audio("⌚ Segment validation: \(availableSegments.count)/\(segmentsSnapshot.count) segments playable for \(audiobook.id.uuidString.prefix(8))")

            // Switch back to main thread to update UI and player
            DispatchQueue.main.async {
                // Discard stale completions if loadSegmentedAudiobook was called again before we finished.
                guard self.loadGeneration == generation else {
                    Log.audio("⌚ Discarding stale segment load (generation mismatch)")
                    return
                }
                if availableSegments.isEmpty {
                    Log.audio("⌚ No local segment files found, requesting transfer from iPhone")
                    self.requestSegmentTransfer(for: audiobook)
                    self.autoplayAfterNextLoadID = nil
                    self.isLoading = false
                    self.errorMessage = "No local files. Requesting from iPhone."
                } else if availableSegments.count < segmentsSnapshot.count {
                    Log.audio("⌚ Some segments missing, setting up available ones and requesting missing")
                    self.setupQueuePlayer(with: availableSegments)
                    self.requestMissingSegments(for: audiobook, available: availableSegments)
                } else {
                    Log.audio("⌚ All segments available locally, setting up queue player")
                    self.setupQueuePlayer(with: segmentsSnapshot)
                }
            }
        }
    }
    
    private func setupQueuePlayer(with segments: [WatchAudioSegment]) {
        let setupRequestStart = CFAbsoluteTimeGetCurrent()
        errorMessage = nil

        // Clean up existing player
        let cleanupStart = CFAbsoluteTimeGetCurrent()
        cleanup()
        Log.playerUI("queueSetup step=cleanup elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - cleanupStart))s")
        hasReportedPlaybackCompletion = false
        queuedSegmentIndices.removeAll()

        // Set up full segment model for timing calculations
        if let book = currentAudiobook {
            audioSegments = book.segments.sorted { $0.segmentIndex < $1.segmentIndex }
            totalSegments = audioSegments.count

            duration = Self.timelineDuration(for: audioSegments, audiobookDuration: book.duration)
        } else {
            audioSegments = []
            totalSegments = 1
            duration = 0
        }

        // Determine which segment to start from
        let savedPosition = currentAudiobook.flatMap { getSavedPosition(for: $0.id) } ?? 0
        let targetPosition = initialStartPosition ?? savedPosition
        let (startSegmentIndex, _) = findSegmentForTime(targetPosition)

        Log.audio("⌚ 🚀 LAZY LOAD: Starting from segment \(startSegmentIndex)/\(audioSegments.count) for position \(targetPosition)s")
        Log.playerUI(
            "queueSetup start segmentCount=\(audioSegments.count) startSegment=\(startSegmentIndex) " +
            "targetPosition=\(String(format: "%.1f", targetPosition))"
        )

        // Move potentially blocking operations to background thread
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let backgroundStart = CFAbsoluteTimeGetCurrent()

            // OPTIMIZATION: Only load segments we need immediately.
            // Queue only a contiguous run from the current position; never skip over
            // a missing segment to a later available one.
            let segmentsToLoadCount = min(3, self.audioSegments.count - startSegmentIndex)
            let loadRange = startSegmentIndex..<(startSegmentIndex + segmentsToLoadCount)

            var backgroundSegmentItems: [AVPlayerItem] = []
            var backgroundSegmentItemGlobalIndices: [Int] = []
            var backgroundPlayerItemTokens: [NSObjectProtocol] = []
            var initialQueuedIndices: Set<Int> = []

            Log.audio("⌚ 🚀 LAZY LOAD: Loading segments \(loadRange.lowerBound)...\(loadRange.upperBound - 1) initially")

            // Create AVPlayerItems only for immediate contiguous segments.
            for (index, segment) in self.audioSegments.enumerated() where loadRange.contains(index) {
                guard let url = self.getLocalSegmentURL(for: self.currentAudiobook?.id ?? UUID(), segment: segment) else {
                    Log.audio("⌚ Segment \(segment.segmentIndex) missing; stopping initial queue at contiguous boundary")
                    break
                }

                let item = AVPlayerItem(url: url)
                backgroundSegmentItems.append(item)
                backgroundSegmentItemGlobalIndices.append(index)
                initialQueuedIndices.insert(segment.segmentIndex)

                // Update progress on main thread
                let progress = Double(backgroundSegmentItems.count) / Double(segmentsToLoadCount)
                DispatchQueue.main.async {
                    self.loadingProgress = progress * 0.8 // Reserve 20% for queue setup
                }

                // Simple completion observer
                let token = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in
                        self?.handleSegmentComplete()
                    }
                }
                backgroundPlayerItemTokens.append(token)

                // Error observer
                let errorToken = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemFailedToPlayToEndTime,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    self?.errorMessage = "Segment playback failed"
                    Log.error("⌚ Segment playback failed")
                }
                backgroundPlayerItemTokens.append(errorToken)
            }

            Log.audio("⌚ 🚀 LAZY LOAD: Initial \(backgroundSegmentItems.count) segments loaded")
            let backgroundElapsed = CFAbsoluteTimeGetCurrent() - backgroundStart

            // Switch back to main thread to update UI and player
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let mainStart = CFAbsoluteTimeGetCurrent()
                Log.playerUI(
                    "queueSetup mainStart preparedItems=\(backgroundSegmentItems.count) " +
                    "backgroundElapsed=\(String(format: "%.3f", backgroundElapsed))s " +
                    "requestElapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - setupRequestStart))s"
                )

                guard !backgroundSegmentItems.isEmpty else {
                    self.autoplayAfterNextLoadID = nil
                    self.isLoading = false
                    self.loadingProgress = 0
                    self.errorMessage = "No playable segments found"
                    Log.playerUI("queueSetup mainComplete result=noPlayableSegments elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - mainStart))s")
                    return
                }

                // Update properties on main thread
                self.segmentItems = backgroundSegmentItems
                self.segmentItemGlobalIndices = backgroundSegmentItemGlobalIndices
                self.playerItemObserverTokens = backgroundPlayerItemTokens
                self.queuedSegmentIndices = initialQueuedIndices
                self.currentSegmentIndex = startSegmentIndex

                // Create queue player with initial segments only
                self.queuePlayer = AVQueuePlayer(items: self.segmentItems)
                self.setupTimeObserver()
                self.setupTimeControlStatusObservation()
                self.queuePlayer?.volume = Float(self.volume)
                self.setupPlayerVolumeObservation()

                // Set up KVO for player status
                if !self.isObservingPlayerStatus {
                    self.queuePlayer?.addObserver(self, forKeyPath: "status", options: [.new, .old], context: nil)
                    self.isObservingPlayerStatus = true
                }

                // Restore playback position if needed
                if let audiobook = self.currentAudiobook {
                    let savedPosition = self.getSavedPosition(for: audiobook.id)
                    let targetPosition = self.initialStartPosition ?? savedPosition
                    if targetPosition > 0 {
                        let seekStart = CFAbsoluteTimeGetCurrent()
                        self.seekToPosition(targetPosition)
                        Log.playerUI("queueSetup step=initialSeek elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - seekStart))s target=\(String(format: "%.1f", targetPosition))")
                    }
                }

                // Clear the one-shot initial position
                self.initialStartPosition = nil
                self.isLoading = false
                self.loadingProgress = 1.0

                Log.audio("⌚ 🚀 LAZY LOAD: Queue player ready with \(self.segmentItems.count)/\(self.audioSegments.count) segments - total duration: \(self.duration)")
                Log.playerUI(
                    "queueSetup mainComplete result=ready queuedItems=\(self.segmentItems.count) " +
                    "totalSegments=\(self.audioSegments.count) elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - mainStart))s " +
                    "totalElapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - setupRequestStart))s"
                )

                let autoplayID = self.autoplayAfterNextLoadID
                self.autoplayAfterNextLoadID = nil
                if let autoplayID, autoplayID == self.currentAudiobook?.id {
                    Log.audio("⌚ Audiobook loaded; starting playback (autoplay requested)")
                    self.play()
                }

                // Load remaining contiguous segments in background (if any).
                let nextLoadStartIndex = startSegmentIndex + backgroundSegmentItems.count
                let remainingSegments = self.audioSegments.count - nextLoadStartIndex
                if remainingSegments > 0 {
                    Log.audio("⌚ 🚀 LAZY LOAD: Loading \(remainingSegments) remaining segments in background...")
                    self.loadRemainingSegmentsInBackground(from: nextLoadStartIndex)
                }
            }
        }
    }

    /// Loads remaining segments in the background without blocking playback
    private func loadRemainingSegmentsInBackground(from startIndex: Int) {
        // Snapshot segments on main thread to avoid data race
        let segmentsSnapshot = self.audioSegments
        let audiobookID = self.currentAudiobook?.id
        let requestStart = CFAbsoluteTimeGetCurrent()
        Log.playerUI("queueSetup remainingStart startIndex=\(startIndex) totalSegments=\(segmentsSnapshot.count)")

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self, let audiobookID = audiobookID else { return }
            let backgroundStart = CFAbsoluteTimeGetCurrent()

            var additionalItems: [AVPlayerItem] = []
            var additionalGlobalIndices: [Int] = []
            var additionalTokens: [NSObjectProtocol] = []
            var additionalQueuedIndices: Set<Int> = []

            // Load remaining segments at lower priority
            for index in startIndex..<segmentsSnapshot.count {
                let segment = segmentsSnapshot[index]

                guard let url = self.getLocalSegmentURL(for: audiobookID, segment: segment) else {
                    Log.audio("⌚ Segment \(segment.segmentIndex) missing; stopping background queue at contiguous boundary")
                    break
                }

                let item = AVPlayerItem(url: url)
                additionalItems.append(item)
                additionalGlobalIndices.append(index)
                additionalQueuedIndices.insert(segment.segmentIndex)

                // Add observers
                let token = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in
                        self?.handleSegmentComplete()
                    }
                }
                additionalTokens.append(token)

                let errorToken = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemFailedToPlayToEndTime,
                    object: item,
                    queue: .main
                ) { [weak self] _ in
                    _ = self
                    Log.error("⌚ Background segment \(index) playback failed")
                }
                additionalTokens.append(errorToken)

                // Log progress every 10 segments
                if (index - startIndex + 1) % 10 == 0 {
                    Log.audio("⌚ 🚀 LAZY LOAD: Background loaded \(index - startIndex + 1)/\(segmentsSnapshot.count - startIndex) segments")
                }
            }

            // Add to player queue on main thread
            DispatchQueue.main.async { [weak self] in
                let mainStart = CFAbsoluteTimeGetCurrent()
                guard let self = self, let player = self.queuePlayer else {
                    for token in additionalTokens {
                        NotificationCenter.default.removeObserver(token)
                    }
                    Log.playerUI(
                        "queueSetup remainingMainComplete result=noPlayer additionalItems=\(additionalItems.count) " +
                        "elapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - mainStart))s"
                    )
                    return
                }

                self.segmentItems.append(contentsOf: additionalItems)
                self.segmentItemGlobalIndices.append(contentsOf: additionalGlobalIndices)
                self.playerItemObserverTokens.append(contentsOf: additionalTokens)
                self.queuedSegmentIndices.formUnion(additionalQueuedIndices)

                // Add items to the end of queue
                for item in additionalItems {
                    player.insert(item, after: nil)
                }

                Log.audio("⌚ 🚀 LAZY LOAD: All \(self.segmentItems.count) segments now loaded and ready")
                Log.playerUI(
                    "queueSetup remainingMainComplete result=ready additionalItems=\(additionalItems.count) " +
                    "totalQueuedItems=\(self.segmentItems.count) backgroundElapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - backgroundStart))s " +
                    "mainElapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - mainStart))s " +
                    "totalElapsed=\(String(format: "%.3f", CFAbsoluteTimeGetCurrent() - requestStart))s"
                )
            }
        }
    }

    private func nextContiguousSegmentIndexToQueue() -> Int? {
        guard !audioSegments.isEmpty else { return nil }

        let queuedGlobalIndices = audioSegments.indices.filter { index in
            queuedSegmentIndices.contains(audioSegments[index].segmentIndex)
        }

        guard let lastQueuedGlobalIndex = queuedGlobalIndices.max() else {
            return currentSegmentIndex < audioSegments.count ? currentSegmentIndex : nil
        }

        let nextIndex = lastQueuedGlobalIndex + 1
        return nextIndex < audioSegments.count ? nextIndex : nil
    }

    private func contiguousAvailableSegments(for audiobookID: UUID, from startIndex: Int) -> [WatchAudioSegment] {
        guard startIndex < audioSegments.count else { return [] }

        var segments: [WatchAudioSegment] = []
        for index in startIndex..<audioSegments.count {
            let segment = audioSegments[index]
            guard hasLocalSegmentFile(for: audiobookID, segment: segment) else {
                break
            }
            segments.append(segment)
        }
        return segments
    }

    // Non-interrupting ingest of a newly downloaded local segment for the current audiobook
    func ingestNewLocalSegment(_ segmentIndex: Int, for audiobook: WatchAudiobook) {
        guard audiobook.id == currentAudiobook?.id else {
            // If this is for another book, just ignore silently
            return
        }
        
        guard let player = queuePlayer else { return }
        guard let nextGlobalIndex = nextContiguousSegmentIndexToQueue() else { return }

        let newSegments = contiguousAvailableSegments(for: audiobook.id, from: nextGlobalIndex)
        guard !newSegments.isEmpty else {
            Log.audio("⌚ Segment \(segmentIndex) arrived, but next contiguous segment is still missing")
            return
        }

        Log.audio("⌚ New contiguous segment(s) available - adding to queue")

        // Remember whether the queue was empty before we insert (stalled waiting for next segment).
        let queueWasEmpty = player.currentItem == nil

        for segment in newSegments {
            if let segmentURL = getLocalSegmentURL(for: audiobook.id, segment: segment) {
                guard let globalIndex = audioSegments.firstIndex(where: { $0.segmentIndex == segment.segmentIndex }) else {
                    continue
                }
                let newItem = AVPlayerItem(url: segmentURL)

                // Set up observers for the new item
                let token = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: newItem, queue: .main) { [weak self] _ in
                    self?.handleSegmentComplete()
                }
                playerItemObserverTokens.append(token)

                // Insert at the end of the queue
                player.insert(newItem, after: nil)
                segmentItems.append(newItem)
                segmentItemGlobalIndices.append(globalIndex)
                queuedSegmentIndices.insert(segment.segmentIndex)

                Log.audio("⌚ Added segment \(segment.segmentIndex) to queue")
            }
        }

        // If the queue player stalled because it ran out of items while the user
        // was still "playing", resume now that the next segment has arrived.
        if queueWasEmpty && isPlaying {
            Log.audio("⌚ Resuming playback after queue stall — next segment arrived")
            startPlaybackAndSyncState(reason: "queue-stall-recovery")
        }

        // Update total segments and duration
        totalSegments = audioSegments.count
        duration = audioSegments.reduce(0) { $0 + $1.duration }
    }
    
    // KVO for player status
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == "status", let player = object as? AVQueuePlayer {
            switch player.status {
            case .readyToPlay:
                Log.audio("⌚ QueuePlayer ready to play with \(segmentItems.count) items")
            case .failed:
                errorMessage = "Player failed: \(player.error?.localizedDescription ?? "Unknown error")"
                Log.error("⌚ QueuePlayer failed: \(player.error?.localizedDescription ?? "Unknown error")")
            case .unknown:
                Log.debug("⌚ QueuePlayer status unknown")
            @unknown default:
                Log.debug("⌚ QueuePlayer status unknown(default)")
            }
        }
    }
    
    private func registerAudioSessionObserversIfNeeded() {
        guard !audioSessionObserversRegistered else { return }

        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        let interruptionToken = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            self?.handleAudioInterruption(notification)
        }

        let routeChangeToken = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            self?.handleRouteChange(notification)
        }

        audioSessionObserverTokens = [interruptionToken, routeChangeToken]
        audioSessionObserversRegistered = true
    }

    private func removeAudioSessionObservers() {
        guard audioSessionObserversRegistered else { return }

        for token in audioSessionObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }

        audioSessionObserverTokens.removeAll()
        audioSessionObserversRegistered = false
    }

    @discardableResult
    private func setSession(active: Bool) -> Bool {
        let success = AudioSessionHelper.setSessionActive(active)
        isSessionActive = active && success
        return success
    }

    private func handleAudioInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let interruptionType = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        switch interruptionType {
        case .began:
            Log.audio("⌚ Audio interruption began")
            wasPlayingBeforeInterruption = playerIsActivelyPlaying()
            // The system takes over; intent is restored if playback auto-resumes.
            clearPlaybackIntent(reason: "interruption-began")
            queuePlayer?.pause()
            isSessionActive = false
            // Direct assignment: we just paused, so isPlaying must be false.
            // syncPlaybackStateFromPlayer() can read stale timeControlStatus
            // (still .playing) because the KVO transition is asynchronous.
            isPlaying = false
            emitNowPlayingIfNeeded(elapsed: currentTime, force: true)

        case .ended:
            Log.audio("⌚ Audio interruption ended")
            let shouldAutoResume = Self.shouldAutoResumeAfterInterruption(
                wasPlayingBeforeInterruption: wasPlayingBeforeInterruption,
                interruptionOptionsValue: userInfo[AVAudioSessionInterruptionOptionKey] as? UInt
            )

            if shouldAutoResume {
                Log.audio("⌚ Auto-resuming playback after interruption")
                isResumingAfterInterruption = true
                resumeAfterInterruptionWithRetry(remainingAttempts: 3)
            } else {
                syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "interruption-ended-no-resume")
            }
            wasPlayingBeforeInterruption = false

        @unknown default:
            break
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }

        let route = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "unknown"
        let wasPlayingBeforeRouteChange = playerIsActivelyPlaying()

        switch reason {
        case .oldDeviceUnavailable:
            Log.audio("⌚ Audio device disconnected (\(route))")
            #if os(watchOS)
            recoverPlaybackIfNeededAfterWatchRouteChange(
                reason: reason,
                route: route,
                wasPlayingBeforeRouteChange: wasPlayingBeforeRouteChange
            )
            #else
            if wasPlayingBeforeRouteChange {
                pause()
            }
            #endif

        case .newDeviceAvailable:
            Log.audio("⌚ New audio device connected (\(route))")
            #if os(watchOS)
            recoverPlaybackIfNeededAfterWatchRouteChange(
                reason: reason,
                route: route,
                wasPlayingBeforeRouteChange: wasPlayingBeforeRouteChange
            )
            // Not playing yet but the user asked for it: the output we were waiting for is here.
            retryStartAfterNewRouteIfNeeded(route: route)
            #endif

        default:
            Log.audio("⌚ Audio route changed (\(route)): \(reason.rawValue)")
            #if os(watchOS)
            recoverPlaybackIfNeededAfterWatchRouteChange(
                reason: reason,
                route: route,
                wasPlayingBeforeRouteChange: wasPlayingBeforeRouteChange
            )
            #endif
        }
    }

    #if os(watchOS)
    private func recoverPlaybackIfNeededAfterWatchRouteChange(
        reason: AVAudioSession.RouteChangeReason,
        route: String,
        wasPlayingBeforeRouteChange: Bool
    ) {
        // Lowering the wrist can trigger a transient route churn on watchOS.
        // AVQueuePlayer may pause even though our desired state is still "playing".

        // If an interruption resume is already in progress, skip route-change
        // recovery to avoid competing play() calls and state conflicts.
        guard !isResumingAfterInterruption else {
            Log.audio("⌚ Route change during interruption resume — skipping to avoid conflict")
            return
        }
        guard wasPlayingBeforeRouteChange else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self else { return }

            let stillPlaying = self.syncPlaybackStateFromPlayer(
                forceNowPlaying: true,
                reason: "route-change-\(reason.rawValue)-check"
            )

            guard !stillPlaying else {
                Log.audio("⌚ Route change settled without pausing playback (\(route), reason=\(reason.rawValue))")
                return
            }

            guard self.queuePlayer != nil else {
                Log.audio("⌚ Route change paused playback but no queue player remained (\(route), reason=\(reason.rawValue))")
                return
            }

            if !self.isSessionActive {
                self.setSession(active: true)
            }

            Log.audio("⌚ Route change paused playback on watchOS; reasserting play (\(route), reason=\(reason.rawValue))")
            self.startPlaybackAndSyncState(
                reason: "route-change-\(reason.rawValue)-resume",
                confirmAfter: 0.15
            )
        }
    }
    #endif

    private func setupTimeObserver() {
        guard let player = queuePlayer else { return }
        
        let interval = CMTime(seconds: 0.5, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self = self else { return }

                // Update current segment index based on queue position
                if !self.audioSegments.isEmpty,
                   let segmentIndex = self.deriveGlobalSegmentIndex(from: self.queuePlayer?.currentItem) {
                    self.currentSegmentIndex = segmentIndex
                }

                let seconds = CMTimeGetSeconds(time)
                self.currentTime = self.calculateAbsoluteTime(from: seconds)

                // Periodically persist position so Continue Listening stays current
                // (mirrors the episode pattern; uses persistAudiobookPosition directly
                //  to avoid spamming iPhone with updatePosition messages)
                if self.currentTime > 0,
                   let bookId = self.currentAudiobook?.id,
                   (self.currentTime - self.lastAudiobookPositionSyncTime) >= self.audiobookPositionSyncInterval {
                    self.lastAudiobookPositionSyncTime = self.currentTime
                    self.persistAudiobookPosition(self.currentTime, for: bookId)
                }

                // Post periodic updates for Now Playing (max once every 2s, no duplicate second emissions).
                self.emitNowPlayingIfNeeded(elapsed: self.currentTime)
            }
        }
    }

    /// KVO observer on AVQueuePlayer.timeControlStatus.
    /// Self-corrects `isPlaying` whenever the player's actual state changes,
    /// eliminating stale-state races after pause()/play() calls.
    private func setupTimeControlStatusObservation() {
        guard let player = queuePlayer else { return }
        timeControlStatusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard player === self.queuePlayer else { return }
                let actuallyPlaying = player.timeControlStatus == .playing
                if self.isPlaying != actuallyPlaying {
                    Log.audio("⌚ timeControlStatus KVO: isPlaying \(self.isPlaying) -> \(actuallyPlaying)")
                    self.isPlaying = actuallyPlaying
                }
                self.handleTimeControlStatusChange(of: player)
                self.emitNowPlayingIfNeeded(elapsed: self.currentTime, force: true)
            }
        }
    }
    
    private func calculateAbsoluteTime(from playerTime: Double) -> Double {
        guard !audioSegments.isEmpty else { return playerTime }

        return Self.absoluteTime(
            from: playerTime,
            currentSegmentIndex: currentSegmentIndex,
            segments: audioSegments,
            audiobookDuration: currentAudiobook?.duration ?? duration
        )
    }
    
    private func updateCurrentSegmentIndex() {
        guard !audioSegments.isEmpty else { return }
        if let globalIndex = deriveGlobalSegmentIndex(from: queuePlayer?.currentItem) {
            currentSegmentIndex = globalIndex
        }
    }

    private func deriveGlobalSegmentIndex(from currentItem: AVPlayerItem?) -> Int? {
        guard let currentItem else { return nil }

        if let urlAsset = currentItem.asset as? AVURLAsset {
            let basename = urlAsset.url.deletingPathExtension().lastPathComponent
            if let markerRange = basename.range(of: "_segment_", options: .backwards) {
                let indexString = String(basename[markerRange.upperBound...])
                if let segmentFileIndex = Int(indexString),
                   let globalIndex = audioSegments.firstIndex(where: { $0.segmentIndex == segmentFileIndex }) {
                    return globalIndex
                }
            }
        }

        if let queuedIndex = segmentItems.firstIndex(of: currentItem) {
            return segmentItemGlobalIndices.indices.contains(queuedIndex) ? segmentItemGlobalIndices[queuedIndex] : queuedIndex
        }
        return nil
    }
    
    private func handleSegmentComplete() {
        // Derive segment index from player's current item instead of manually incrementing.
        updateCurrentSegmentIndex()
        guard queuePlayer?.currentItem == nil else { return }
        if currentSegmentIndex >= totalSegments - 1 {
            handlePlaybackComplete()
        }
    }
    
    private func handlePlaybackComplete() {
        guard !hasReportedPlaybackCompletion else { return }
        hasReportedPlaybackCompletion = true
        clearPlaybackIntent(reason: "audiobook-complete")
        syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "audiobook-complete")
        Log.info("⌚ All segments completed - audiobook finished")
        
        if let audiobook = currentAudiobook {
            let finalTime = duration > 0 ? duration : currentTime
            onAudiobookCompleted?(audiobook.id, finalTime)
            notifyPhone(Self.audiobookCompletedMessage(audiobookId: audiobook.id, finishedAt: Date()))
        }
    }

    /// "timestamp" is when the book actually finished (not when the message is delivered; a
    /// queued message can arrive much later), so the phone can run its newer-wins check.
    nonisolated static func audiobookCompletedMessage(audiobookId: UUID, finishedAt: Date) -> [String: Any] {
        [
            "action": "markCompleted",
            "audiobookId": audiobookId.uuidString,
            "timestamp": finishedAt.timeIntervalSince1970
        ]
    }
    
    func play() {
        // A failed or missing episode item cannot be revived by player.play(): rebuild it first.
        if shouldReloadEpisodeBeforePlay() {
            reloadCurrentEpisodeForPlay()
            return
        }

        guard queuePlayer != nil else {
            errorMessage = "No audio loaded"
            Log.error("⌚ No queue player available")
            return
        }

        errorMessage = nil
        // The session is activated (route picker on watchOS) and the phone is told once the player has
        // actually been asked to start; see startPlaybackWhenSessionReady / startPlayerNow.
        requestPlaybackStart(reason: "manual-play", sendStartMessage: true)
        Log.audio("⌚ Play requested at rate: \(playbackRate)")
    }
    
    func pause() {
        // Pause wins over everything that is still pending (session activation, retries, timeout).
        clearPlaybackIntent(reason: "pause")
        queuePlayer?.pause()
        let playbackPaused = syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "manual-pause")
        
        // Save current position
        if let audiobook = currentAudiobook {
            savePosition(currentTime, for: audiobook.id)
        }
        
        // Notify iPhone of playback state change
        notifyPhone(playbackStateMessage(isPlaying: playbackPaused))

        // Release the audio session so watchOS can dim the screen and save battery
        if isSessionActive {
            setSession(active: false)
        }

        Log.audio("⌚ Playback paused")
    }
    
    func seek(to time: Double) {
        Log.audio("⌚ Seek requested to: \(time)")
        // A seek by the listener (crown scrub, skip buttons, remote commands) that lands in an ad
        // lets that ad play; the automatic skip below is flagged so it is not mistaken for one.
        if !adSkipSeekInProgress { adSkip.userSeek(to: time) }
        seekToPosition(time)

        // Save position
        if let audiobook = currentAudiobook {
            savePosition(time, for: audiobook.id)
        }

        // Broadcast state change for Now Playing integration
        emitNowPlayingIfNeeded(elapsed: currentTime, force: true)

        Log.audio("⌚ Seek completed to: \(time)")
    }

    // MARK: - Optimized Segment Finding

    /// Efficiently finds the segment index and offset for a given playback time
    private func findSegmentForTime(_ time: Double) -> (index: Int, offsetInSegment: Double) {
        Self.segmentForTime(
            time,
            segments: audioSegments,
            audiobookDuration: currentAudiobook?.duration ?? duration
        )
    }

    private func startTimeForSegment(at targetIndex: Int) -> Double {
        guard audioSegments.indices.contains(targetIndex) else { return currentTime }
        return Self.startTimeForSegment(
            at: targetIndex,
            segments: audioSegments,
            audiobookDuration: currentAudiobook?.duration ?? duration
        )
    }

    /// Rebuilds the AVQueuePlayer from a global segment index.
    private func rebuildQueueFromGlobalSegmentIndex(_ startIndex: Int) -> Bool {
        guard let player = queuePlayer,
              let queueOffset = Self.queueOffset(
                forGlobalSegmentIndex: startIndex,
                queuedGlobalIndices: segmentItemGlobalIndices
              ) else { return false }

        player.removeAllItems()
        for i in queueOffset..<segmentItems.count {
            player.insert(segmentItems[i], after: nil)
        }
        currentSegmentIndex = startIndex
        return true
    }

    private func rebuildQueueFromLocalFiles(startIndex: Int) -> Bool {
        guard let player = queuePlayer,
              let audiobookID = currentAudiobook?.id,
              audioSegments.indices.contains(startIndex) else { return false }

        var rebuiltItems: [AVPlayerItem] = []
        var rebuiltGlobalIndices: [Int] = []
        var rebuiltQueuedIndices: Set<Int> = []
        var rebuiltTokens: [NSObjectProtocol] = []

        for index in startIndex..<audioSegments.count {
            let segment = audioSegments[index]
            guard let url = getLocalSegmentURL(for: audiobookID, segment: segment) else {
                Log.audio("⌚ Seek target queue rebuild stopped at missing segment \(segment.segmentIndex)")
                break
            }

            let item = AVPlayerItem(url: url)
            rebuiltItems.append(item)
            rebuiltGlobalIndices.append(index)
            rebuiltQueuedIndices.insert(segment.segmentIndex)

            let token = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleSegmentComplete()
                }
            }
            rebuiltTokens.append(token)

            let errorToken = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                self?.errorMessage = "Segment playback failed"
                Log.error("⌚ Rebuilt segment \(segment.segmentIndex) playback failed")
            }
            rebuiltTokens.append(errorToken)
        }

        guard !rebuiltItems.isEmpty else { return false }

        for token in playerItemObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        playerItemObserverTokens = rebuiltTokens

        player.removeAllItems()
        for item in rebuiltItems {
            player.insert(item, after: nil)
        }

        segmentItems = rebuiltItems
        segmentItemGlobalIndices = rebuiltGlobalIndices
        queuedSegmentIndices = rebuiltQueuedIndices
        currentSegmentIndex = startIndex

        return true
    }

    private func seekToPosition(_ time: Double) {
        guard let player = queuePlayer else { return }

        // Sanitize incoming time (avoid NaN and clamp to known duration when available)
        var targetTime = time
        if !targetTime.isFinite || targetTime < 0 { targetTime = 0 }
        if duration.isFinite && duration > 0 { targetTime = min(targetTime, duration) }

        if audioSegments.isEmpty {
            // For single file, seek directly
            let cmTime = CMTime(seconds: targetTime, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
            player.seek(to: cmTime)
            currentTime = targetTime
            return
        }

        // Use optimized segment finding
        let (targetIndex, segmentTime) = findSegmentForTime(targetTime)

        Log.audio("⌚ Seek: target=\(targetTime)s, targetSegment=\(targetIndex), offsetInSegment=\(segmentTime)s")

        // Navigate to target segment if different from current
        if targetIndex != currentSegmentIndex {
            let didRebuild = rebuildQueueFromGlobalSegmentIndex(targetIndex) ||
                rebuildQueueFromLocalFiles(startIndex: targetIndex)
            guard didRebuild else {
                if let audiobook = currentAudiobook {
                    requestMissingSegments(for: audiobook, available: audioSegments.filter { segment in
                        hasLocalSegmentFile(for: audiobook.id, segment: segment)
                    })
                }
                errorMessage = "Segment unavailable. Requesting from iPhone."
                Log.error("⌚ Seek failed: target segment \(targetIndex) unavailable")
                return
            }
        }

        // Seek within the segment
        let cmTime = CMTime(seconds: segmentTime, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        player.seek(to: cmTime)
        currentTime = targetTime
    }
    
    func skipForward(_ seconds: Double = 15.0) {
        // Compute target from current time; clamp only if we have a valid duration
        var target = currentTime + seconds
        if duration.isFinite && duration > 0 { target = min(target, duration) }
        if !target.isFinite { target = currentTime } // defensive: avoid NaN

        Log.audio("⌚ Skip forward: current=\(currentTime), target=\(target), duration=\(duration)")
        seek(to: target)
    }
    
    func skipBackward(_ seconds: Double = 15.0) {
        var target = currentTime - seconds
        if !target.isFinite || target < 0 { target = 0 }
        seek(to: target)
    }
    
    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        queuePlayer?.defaultRate = rate
        if playerIsActivelyPlaying() {
            queuePlayer?.rate = rate
        }
        if let key = playbackSpeedKey {
            var speeds = storedPlaybackSpeeds
            speeds[key] = ["rate": Double(rate), "updatedAt": Date().timeIntervalSince1970]
            storedPlaybackSpeeds = speeds
            playbackSpeedChangeHandler?(playbackSpeedEntries())
        }

        // Broadcast state change for Now Playing integration
        emitNowPlayingIfNeeded(elapsed: currentTime, force: true)

        Log.audio("⌚ Playback rate set to: \(rate)")
    }
    
    /// Speed is remembered per audiobook and per podcast show (all episodes of a show share it),
    /// and synced with the iPhone: for each book or show the most recent change wins.
    private static let playbackSpeedsDefaultsKey = "watch_playback_speeds_v2"

    /// Called with the full speed map whenever the user changes speed during local playback.
    var playbackSpeedChangeHandler: (([[String: Any]]) -> Void)?

    private var storedPlaybackSpeeds: [String: [String: Double]] {
        get { UserDefaults.standard.dictionary(forKey: Self.playbackSpeedsDefaultsKey) as? [String: [String: Double]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.playbackSpeedsDefaultsKey) }
    }

    func playbackSpeedEntries() -> [[String: Any]] {
        storedPlaybackSpeeds.compactMap { key, value in
            guard let rate = value["rate"], let updatedAt = value["updatedAt"] else { return nil }
            return ["key": key, "rate": rate, "updatedAt": updatedAt]
        }
    }

    /// Adopt iPhone speeds that are newer than ours; re-applies the loaded item's speed if it changed.
    func mergePlaybackSpeeds(_ entries: [[String: Any]]) {
        var speeds = storedPlaybackSpeeds
        var currentChanged = false
        for entry in entries {
            guard let key = entry["key"] as? String,
                  let rate = (entry["rate"] as? NSNumber)?.doubleValue, rate.isFinite, rate > 0,
                  let updatedAt = (entry["updatedAt"] as? NSNumber)?.doubleValue else { continue }
            if let existing = speeds[key]?["updatedAt"], existing >= updatedAt { continue }
            speeds[key] = ["rate": min(max(rate, 0.5), 2.0), "updatedAt": updatedAt]
            if key == playbackSpeedKey { currentChanged = true }
        }
        storedPlaybackSpeeds = speeds
        guard currentChanged else { return }
        applyStoredPlaybackRate()
        if playerIsActivelyPlaying() {
            queuePlayer?.rate = playbackRate
        }
        emitNowPlayingIfNeeded(elapsed: currentTime, force: true)
        Log.audio("⌚ Playback rate synced from iPhone: \(playbackRate)")
    }

    private var playbackSpeedKey: String? {
        if let audiobookId = currentAudiobook?.id { return "audiobook:\(audiobookId.uuidString)" }
        if let podcastId = currentEpisode?.podcastId { return "podcast:\(podcastId.uuidString)" }
        return nil
    }

    private func applyStoredPlaybackRate() {
        let rate = playbackSpeedKey.flatMap { storedPlaybackSpeeds[$0]?["rate"] }.map { Float($0) } ?? 1.0
        playbackRate = rate
        queuePlayer?.defaultRate = rate
    }

    func setVolume(_ newVolume: Double) {
        let clamped = max(0.0, min(1.0, newVolume))
        volume = clamped
        queuePlayer?.volume = Float(clamped)
        lastVolumeChangeTime = Date()
        Log.audio("⌚ Volume set to: \(String(format: "%.2f", clamped))")
    }

    func applyTemporaryVolume(_ newVolume: Double) {
        let clamped = max(0.0, min(1.0, newVolume))
        volume = clamped
        queuePlayer?.volume = Float(clamped)
        lastVolumeChangeTime = Date()
    }
    
    private func requestSegmentTransfer(for audiobook: WatchAudiobook) {
        notifyPhone([
            "action": "requestSegmentTransfer",
            "audiobookId": audiobook.id.uuidString
        ])
    }
    
    private func requestMissingSegments(for audiobook: WatchAudiobook, available: [WatchAudioSegment]) {
        let availableIndices = Set(available.map { $0.segmentIndex })
        let missingIndices = audioSegments.compactMap { segment in
            availableIndices.contains(segment.segmentIndex) ? nil : segment.segmentIndex
        }
        
        notifyPhone([
            "action": "requestMissingSegments",
            "audiobookId": audiobook.id.uuidString,
            "missingSegments": missingIndices
        ])
    }
    
    func hasLocalAudioFile(for audiobookId: UUID) -> Bool {
        if localAudiobookFileCache == nil {
            localAudiobookFileCache = rebuildAudiobookFileCache()
        }
        return localAudiobookFileCache?.contains(audiobookId) ?? false
    }

    func hasLocalEpisodeFile(for episodeId: UUID) -> Bool {
        if localEpisodeFileCache == nil {
            localEpisodeFileCache = rebuildEpisodeFileCache()
        }
        return localEpisodeFileCache?.contains(episodeId) ?? false
    }
    
    private func hasLocalSegmentFile(for audiobookId: UUID, segment: WatchAudioSegment) -> Bool {
        return getLocalSegmentURL(for: audiobookId, segment: segment) != nil
    }

    // MARK: - Segment Navigation
    func jumpToNextSegment() {
        guard !audioSegments.isEmpty else { return }

        let targetIndex = min(currentSegmentIndex + 1, audioSegments.count - 1)
        guard targetIndex != currentSegmentIndex else { return }

        seek(to: startTimeForSegment(at: targetIndex))
    }

    func jumpToPreviousSegment() {
        guard !audioSegments.isEmpty else { return }

        let targetIndex = max(currentSegmentIndex - 1, 0)
        guard targetIndex != currentSegmentIndex else { return }

        seek(to: startTimeForSegment(at: targetIndex))
    }


    private func getLocalSegmentURL(for audiobookId: UUID, segment: WatchAudioSegment) -> URL? {
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let filename = WatchStorageManager.shared.segmentFilename(
            audiobookId: audiobookId,
            segmentIndex: segment.segmentIndex
        )
        let segmentURL = documentsPath.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: segmentURL.path) else { return nil }

        let fileInfo = WatchStorageManager.shared.segmentFileInfo(
            audiobookId: audiobookId,
            segmentIndex: segment.segmentIndex
        )
        let actualSize = fileInfo?.size ?? {
            let attrs = try? FileManager.default.attributesOfItem(atPath: segmentURL.path)
            return (attrs?[.size] as? NSNumber)?.int64Value
        }()

        let identityCheck = Self.segmentIdentityCheck(
            expected: segment,
            actualSegmentId: fileInfo?.segmentId,
            actualChecksum: fileInfo?.checksum,
            actualFileSize: actualSize
        )
        // A file good enough to not purge (grandfathered) is good enough to play.
        if case .mismatch(let reason) = identityCheck {
            Log.audio("⌚ Segment \(segment.segmentIndex) rejected for local playback: \(reason)")
            return nil
        }

        return segmentURL
    }

    // MARK: - Episode Playback

    /// Loads a downloaded episode and starts playing it. The start position is the Watch's stored
    /// position (`episode_position_<id>`); callers that want the iPhone's newer position write it there
    /// first (`WatchEpisodePositionResolver.resolveAndPersist`, done by `playLocalEpisode`).
    func loadEpisode(episode: WatchEpisode, fileURL: URL) {
        episodeRecoveryAttempts = 0
        let startPosition = getSavedEpisodePosition(for: episode.id)
        startEpisode(
            episode: episode,
            fileURL: fileURL,
            startPosition: startPosition,
            autoplay: true,
            sendStartMessage: false,
            reason: "episode-autoplay"
        )
        Log.audio("⌚ Episode loaded: \(episode.id.uuidString.prefix(8)) file=\(fileURL.lastPathComponent) start=\(Int(startPosition))s duration=\(Int(episode.duration))s")
    }

    /// Builds the single-item player for an episode. Used for the first load and to rebuild the item
    /// after a failure (`isRecovery`), keeping the episode, file and position.
    private func startEpisode(
        episode: WatchEpisode,
        fileURL: URL,
        startPosition: Double,
        autoplay: Bool,
        sendStartMessage: Bool,
        reason: String
    ) {
        // Clean up any existing playback
        cleanup()
        hasReportedPlaybackCompletion = false
        hasMarkedEpisodePlayed = false
        currentAudiobook = nil
        currentEpisode = episode
        currentEpisodeFileURL = fileURL
        lastGoodEpisodePosition = startPosition
        failureHandledItem = nil
        applyStoredPlaybackRate()
        lastEpisodePositionSyncTime = 0
        errorMessage = nil
        isLoading = true

        let item = AVPlayerItem(url: fileURL)
        currentEpisodeItem = item

        // Completion observer
        let token = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.handleEpisodeCompletion(episodeId: episode.id)
        }
        playerItemObserverTokens.append(token)

        // Error observer
        let errorToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self, weak item] in
                guard let self, let item else { return }
                self.handleEpisodeItemFailure(item: item, reason: "failed-to-play-to-end", error: error)
            }
        }
        playerItemObserverTokens.append(errorToken)

        // Item status: `.failed` can happen before any playback (unreadable file, route problems).
        episodeItemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let status = item.status
            let error = item.error
            Task { @MainActor [weak self, weak item] in
                guard let self, let item else { return }
                switch status {
                case .failed:
                    self.handleEpisodeItemFailure(item: item, reason: "item-status-failed", error: error)
                case .readyToPlay:
                    Log.audio("⌚ Episode item ready: \(self.playerStateSummary())")
                default:
                    break
                }
            }
        }

        // Create a single-item queue player
        queuePlayer = AVQueuePlayer(playerItem: item)
        queuePlayer?.volume = Float(volume)
        setupPlayerVolumeObservation()
        setupTimeControlStatusObservation()
        configureAdSkip(startPosition: startPosition)

        // Set up time observer for position tracking and periodic save
        let interval = CMTime(seconds: 0.5, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserver = queuePlayer?.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self else { return }
            let seconds = time.seconds
            guard seconds.isFinite else { return }
            self.currentTime = seconds

            // Ad skipping (PP-3): only while this episode has ranges; otherwise nothing changes.
            if self.adSkip.hasRanges { self.handleAdSkipTick(seconds) }

            // Remember the last position that was really played, for rebuilding a failed item.
            if self.queuePlayer?.timeControlStatus == .playing {
                self.lastGoodEpisodePosition = seconds
                if self.episodeRecoveryAttempts > 0, seconds > self.recoveryStartPosition + 10 {
                    self.episodeRecoveryAttempts = 0
                }
            }

            // Read duration from the item if available
            let rawDuration = item.duration.seconds
            if rawDuration.isFinite && rawDuration > 0 {
                self.duration = rawDuration
                if self.adSkip.hasRanges { self.adSkip.configure(ranges: self.adSkip.ranges, duration: rawDuration) }
            }

            // Periodically save/report position without duplicate bursts.
            if seconds > 0 && (seconds - self.lastEpisodePositionSyncTime) >= self.episodePositionSyncInterval {
                self.lastEpisodePositionSyncTime = seconds
                self.saveEpisodePosition(for: episode.id, time: seconds)
                self.onEpisodePositionUpdate?(episode.id, seconds)
            }

            // Mark played at 95% threshold (once per episode load) without resetting
            // the resume position. Final reset happens at actual completion.
            let effectiveDuration = self.duration > 0 ? self.duration : episode.duration
            if !self.hasMarkedEpisodePlayed,
               effectiveDuration > 0,
               seconds / effectiveDuration >= self.episodePlayedThreshold {
                self.hasMarkedEpisodePlayed = true
                UserDefaults.standard.set(true, forKey: "episode_played_\(episode.id.uuidString)")
                self.onEpisodeMarkedPlayed?(episode.id, seconds)
            }

            // Keep system now-playing metadata fresh during episode playback.
            self.emitNowPlayingIfNeeded(elapsed: seconds)
        }

        // Restore the start position
        if startPosition > 0 {
            let target = CMTime(seconds: startPosition, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
            item.seek(to: target, completionHandler: nil)
            currentTime = startPosition
        }
        lastEpisodePositionSyncTime = startPosition

        isLoading = false
        duration = episode.duration

        Log.audio("⌚ Episode player created (\(reason)): \(playerStateSummary())")

        if autoplay {
            requestPlaybackStart(reason: reason, sendStartMessage: sendStartMessage)
        }
    }

    // MARK: Ad skipping (PP-3)

    /// Loads the stored ranges for the episode that was just built. A resume position inside an
    /// ad is still skipped, but ticks from before the seek lands are ignored.
    private func configureAdSkip(startPosition: Double) {
        // A fresh AVPlayerItem was just made from the file on disk: stored ranges fit it.
        replacedFileGuard.itemCreated()
        let stored = currentEpisode.map { adRangeStore.ranges(for: $0.id) } ?? []
        let ranges = WatchAdSkipWiring.rangesToConfigure(isEpisode: currentEpisode != nil && currentAudiobook == nil, stored: stored)
        adSkip.reset()
        adSkip.configure(ranges: ranges, duration: currentEpisode?.duration ?? 0)
        adSkip.expectResume(at: startPosition)
    }

    /// A file for this episode was just written on the Watch. If the episode is loaded, the player
    /// still plays the old file (replacing a file unlinks the old one; the open item keeps reading
    /// it): ad skipping for it stays off until the item is rebuilt from the new file.
    func episodeFileReplacedOnDisk(_ id: UUID) {
        let loaded = currentAudiobook == nil ? currentEpisode?.id : nil
        guard replacedFileGuard.fileArrived(id: id, loadedEpisodeID: loaded) else { return }
        adSkip.reset()
        dismissAdSkipEvent()
        Log.audio("⌚ File replaced while loaded: ad skipping off until the episode is reloaded")
    }

    /// The phone sent new ranges (or withdrew them) for these episodes; pick them up for the
    /// loaded one without interrupting playback.
    func adRangesDidChange(for ids: Set<UUID>) {
        guard let episode = currentEpisode, ids.contains(episode.id),
              !replacedFileGuard.isSuppressed(episode.id) else { return }
        let ranges = WatchAdSkipWiring.rangesToConfigure(isEpisode: currentAudiobook == nil, stored: adRangeStore.ranges(for: episode.id))
        adSkip.configure(ranges: ranges, duration: duration > 0 ? duration : episode.duration)
        if ranges.isEmpty { dismissAdSkipEvent() }
    }

    private func clearAdSkip() {
        adSkip.reset()
        dismissAdSkipEvent()
    }

    private func handleAdSkipTick(_ time: Double) {
        guard let decision = WatchAdSkipWiring.decide(
            controller: &adSkip, time: time, isPlaying: isPlaying,
            isEpisode: currentEpisode != nil && currentAudiobook == nil
        ) else { return }
        // The normal seek path: Now Playing, position reporting and the sleep timer keep working.
        adSkipSeekInProgress = true
        seek(to: decision.target)
        adSkipSeekInProgress = false

        let event = AdSkipEvent(range: decision.range, skippedFrom: time, skippedTo: decision.target)
        adSkipEvent = event
        WKInterfaceDevice.current().play(.click)
        adSkipEventClearTask?.cancel()
        adSkipEventClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(WatchAdSkipWiring.overlayDuration))
            guard !Task.isCancelled, self?.adSkipEvent?.id == event.id else { return }
            self?.adSkipEvent = nil
        }
    }

    /// "Undo" on the overlay: back to the start of the ad, which then plays.
    func undoAdSkip() {
        guard let event = adSkipEvent else { return }
        dismissAdSkipEvent()
        seek(to: max(0, event.range.start))
    }

    func dismissAdSkipEvent() {
        adSkipEventClearTask?.cancel()
        adSkipEventClearTask = nil
        if adSkipEvent != nil { adSkipEvent = nil }
    }

    // MARK: Episode failure recovery

    /// `play()` must not just call `player.play()` on an item that failed or is gone.
    private func shouldReloadEpisodeBeforePlay() -> Bool {
        guard currentEpisode != nil, currentEpisodeFileURL != nil, !hasReportedPlaybackCompletion else { return false }
        guard let item = queuePlayer?.currentItem else { return true }
        return item.status == .failed
    }

    private func reloadCurrentEpisodeForPlay() {
        guard let episode = currentEpisode, let fileURL = currentEpisodeFileURL else { return }
        let position = lastGoodEpisodePosition > 0 ? lastGoodEpisodePosition : max(0, currentTime)
        episodeRecoveryAttempts = 0
        recoveryStartPosition = position
        Log.audio("⌚ Play on a failed/missing episode item; reloading \(episode.id.uuidString.prefix(8)) at \(Int(position))s")
        startEpisode(
            episode: episode,
            fileURL: fileURL,
            startPosition: position,
            autoplay: true,
            sendStartMessage: true,
            reason: "manual-play-reload"
        )
    }

    /// An episode item failed (`AVPlayerItemFailedToPlayToEndTime` or `status == .failed`), typically because
    /// the AirPods dropped. Rebuild the item at the last good position; resume only if the user still wants
    /// playback and a non-speaker output is connected, otherwise stay paused with the episode ready.
    /// Bounded: after `maxEpisodeRecoveryAttempts` it gives up, logs and tells the user.
    private func handleEpisodeItemFailure(item: AVPlayerItem, reason: String, error: Error?) {
        guard item === currentEpisodeItem, failureHandledItem !== item else { return }
        failureHandledItem = item
        let errorText: String
        if let failure = (error ?? item.error) as NSError? {
            errorText = "\(failure.domain)/\(failure.code) \(failure.localizedDescription)"
        } else {
            errorText = "none"
        }
        Log.error("⌚ Episode playback failed (\(reason)): error=\(errorText). \(playerStateSummary())")

        guard let episode = currentEpisode, let fileURL = currentEpisodeFileURL else {
            errorMessage = "Episode playback failed"
            clearPlaybackIntent(reason: "episode-failed-no-context")
            return
        }
        let position = lastGoodEpisodePosition > 0 ? lastGoodEpisodePosition : max(0, currentTime)
        guard episodeRecoveryAttempts < maxEpisodeRecoveryAttempts else {
            Log.error("⌚ Episode recovery gave up after \(episodeRecoveryAttempts) attempts at \(Int(position))s")
            errorMessage = "Episode playback failed"
            clearPlaybackIntent(reason: "episode-recovery-exhausted")
            queuePlayer?.pause()
            syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "episode-recovery-exhausted")
            if isSessionActive { setSession(active: false) }
            onUserMessage?("Playback failed. Tap play to retry")
            return
        }

        episodeRecoveryAttempts += 1
        recoveryStartPosition = position
        let wantsPlayback = playbackIntent
        let routeAvailable = Self.hasNonSpeakerOutput(AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType))
        let resume = wantsPlayback && routeAvailable
        Log.audio("⌚ Rebuilding episode item (attempt \(episodeRecoveryAttempts)/\(maxEpisodeRecoveryAttempts)) at \(Int(position))s; wantsPlayback=\(wantsPlayback) outputAvailable=\(routeAvailable) resume=\(resume)")
        startEpisode(
            episode: episode,
            fileURL: fileURL,
            startPosition: position,
            autoplay: resume,
            sendStartMessage: false,
            reason: "episode-recovery"
        )
        if !resume {
            // Ready and paused; the phone should not think the Watch is still playing.
            syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "episode-recovery-paused")
            if wantsPlayback { notifyPhone(playbackStateMessage(isPlaying: false)) }
        }
    }

    private func getSavedEpisodePosition(for episodeId: UUID) -> Double {
        return UserDefaults.standard.double(forKey: "episode_position_\(episodeId.uuidString)")
    }

    private func saveEpisodePosition(for episodeId: UUID, time: Double) {
        UserDefaults.standard.set(time, forKey: "episode_position_\(episodeId.uuidString)")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "episode_position_updated_\(episodeId.uuidString)")
    }

    private func handleEpisodeCompletion(episodeId: UUID) {
        guard !hasReportedPlaybackCompletion else { return }
        hasReportedPlaybackCompletion = true
        clearPlaybackIntent(reason: "episode-complete")
        syncPlaybackStateFromPlayer(forceNowPlaying: true, reason: "episode-complete")
        let finalTime = duration > 0 ? duration : currentTime

        // Ensure the played flag is set even if the 95% threshold was never crossed
        // (e.g. scrubbed to end), then reset the stored resume position at completion.
        if !hasMarkedEpisodePlayed {
            UserDefaults.standard.set(true, forKey: "episode_played_\(episodeId.uuidString)")
            onEpisodeMarkedPlayed?(episodeId, finalTime)
        }

        saveEpisodePosition(for: episodeId, time: 0)

        // Notify via callback (WatchViewModel handles WCSession)
        onEpisodeCompleted?(episodeId, finalTime)

        Log.info("⌚ Episode playback completed: \(episodeId.uuidString)")
    }

    func unload() {
        clearPlaybackIntent(reason: "unload")
        cleanup(deactivateSession: true)
        Log.info("🧹 Unloaded audio player")
    }
    
    private func cleanup(deactivateSession: Bool = false) {
        // Nothing is playing or about to play after a cleanup; callers that rebuild (episode recovery)
        // capture the intent first and request a new start afterwards.
        clearPlaybackIntent(reason: "cleanup")
        episodeItemStatusObservation?.invalidate()
        episodeItemStatusObservation = nil
        failureHandledItem = nil
        currentEpisodeItem = nil
        currentEpisodeFileURL = nil

        // Clean up volume observer
        volumeObserver?.invalidate()
        volumeObserver = nil

        // Invalidate timeControlStatus KVO before tearing down player
        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = nil

        if let observer = timeObserver {
            queuePlayer?.removeTimeObserver(observer)
            timeObserver = nil
        }

        // Remove KVO before tearing down player to avoid crashes
        if isObservingPlayerStatus, let player = queuePlayer {
            player.removeObserver(self, forKeyPath: "status", context: nil)
            isObservingPlayerStatus = false
        }
        queuePlayer?.pause()
        // Deactivate session only on full unload (not during routine rebuilds)
        if deactivateSession && isSessionActive {
            setSession(active: false)
        }
        queuePlayer = nil
        segmentItems.removeAll()
        segmentItemGlobalIndices.removeAll()
        queuedSegmentIndices.removeAll()
        audioSegments.removeAll()

        // Remove all block-based item observers
        for token in playerItemObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        playerItemObserverTokens.removeAll()

        syncPlaybackStateFromPlayer(reason: "cleanup")
        currentTime = 0
        duration = 0
        currentSegmentIndex = 0
        totalSegments = 1
        currentEpisode = nil
        clearAdSkip()
        lastEpisodePositionSyncTime = 0
        lastAudiobookPositionSyncTime = 0
    }

    /// Immediately persist the current position and notify the phone, bypassing the
    /// periodic sync interval. Called on watch-app backgrounding and on leaving local
    /// mode so at most a moment of progress — not the full 15 s interval — can be
    /// lost if the app is suspended or killed (P2/P3).
    func flushPositionNow(reason: String) {
        guard currentTime > 0 else { return }
        if let audiobook = currentAudiobook {
            savePosition(currentTime, for: audiobook.id)
            lastAudiobookPositionSyncTime = currentTime
        } else if let episode = currentEpisode {
            saveEpisodePosition(for: episode.id, time: currentTime)
            lastEpisodePositionSyncTime = currentTime
        } else {
            return
        }
        Log.audio("⌚ Position flush (\(reason)): t=\(Int(currentTime))s")
    }

    private func savePosition(_ position: Double, for audiobookId: UUID) {
        persistAudiobookPosition(position, for: audiobookId)

        // Notify iPhone to update Core Data as single source of truth
        notifyPhone([
            "action": "updatePosition",
            "audiobookId": audiobookId.uuidString,
            "currentTime": position,
            "timestamp": Date().timeIntervalSince1970,
            "positionUpdatedAt": Date().timeIntervalSince1970
        ])
    }

    func persistAudiobookPosition(_ position: Double, for audiobookId: UUID) {
        UserDefaults.standard.set(position, forKey: "position_\(audiobookId.uuidString)")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "position_updated_\(audiobookId.uuidString)")
    }
    
    
    private func getSavedPosition(for audiobookId: UUID) -> Double {
        return UserDefaults.standard.double(forKey: "position_\(audiobookId.uuidString)")
    }
    
    deinit {
        // Cleanup synchronously - cannot call async methods in deinit
        if isObservingPlayerStatus, let player = queuePlayer {
            player.removeObserver(self, forKeyPath: "status", context: nil)
            isObservingPlayerStatus = false
        }
        volumeObserver?.invalidate()
        timeControlStatusObservation?.invalidate()
        episodeItemStatusObservation?.invalidate()
        startingTimeoutTask?.cancel()
        if let observer = timeObserver {
            queuePlayer?.removeTimeObserver(observer)
        }
        queuePlayer?.pause()
        // Remove any outstanding NotificationCenter observers
        for token in playerItemObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        // Inline audio session observer cleanup (deinit cannot call isolated methods)
        if audioSessionObserversRegistered {
            for token in audioSessionObserverTokens {
                NotificationCenter.default.removeObserver(token)
            }
        }
        Log.info("🧹 WatchAudioManager cleaned up")
    }
}
