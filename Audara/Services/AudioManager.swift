import AVFoundation
import Combine
import MediaPlayer
import WatchConnectivity
import UIKit
import CoreData
import os

private let logAudio = Logger(subsystem: "com.audara.app", category: "audio")

enum PlaybackCompletionUserInfoKey {
    static let playableId = "playableId"
    static let playableType = "playableType"
    static let sleepTimerRemaining = "sleepTimerRemaining"
}

private struct AudioChapterCacheInfo {
    let chapters: [AudioManager.ChapterInfo]
    let lastModified: Date?
    let cachedAt: Date
}

private actor ChapterCacheStore {
    private var cache: [URL: AudioChapterCacheInfo] = [:]

    func get(_ url: URL) -> AudioChapterCacheInfo? {
        cache[url]
    }

    func set(_ info: AudioChapterCacheInfo, for url: URL) {
        cache[url] = info
    }

    func remove(_ url: URL) {
        cache.removeValue(forKey: url)
    }
}

struct SleepTimerMath {
    static func shouldRearm(
        armed: Bool,
        active: Bool,
        lastMinutes: Int,
        armedPlayableId: UUID?,
        currentPlayableId: UUID?
    ) -> Bool {
        guard armed, !active, lastMinutes > 0 else { return false }
        guard let armedPlayableId, let currentPlayableId else { return false }
        return armedPlayableId == currentPlayableId
    }

    static func rewindTarget(currentTime: TimeInterval, rewindWindow: TimeInterval) -> TimeInterval {
        max(0, currentTime - max(0, rewindWindow))
    }

    static func scaledPlayerVolume(
        originalEffectiveVolume: Double,
        originalPlayerVolume: Float,
        currentEffectiveVolume: Double
    ) -> Float {
        guard originalEffectiveVolume > 0 else { return 0 }

        let clampedEffectiveVolume = max(0.0, min(originalEffectiveVolume, currentEffectiveVolume))
        let ratio = clampedEffectiveVolume / originalEffectiveVolume
        let scaled = Double(originalPlayerVolume) * ratio
        return Float(max(0.0, min(1.0, scaled)))
    }
}

enum AudioError: LocalizedError, Identifiable {
    var id: String { localizedDescription }
    case invalidFileURL
    case fileNotFound
    case permissionDenied
    case playerInitializationFailed
    case playbackError(String)
    case decodingError(String)
    /// The audio file exists on disk but AVFoundation could not open it as a
    /// playable asset — typically an incomplete/interrupted download or a
    /// corrupted file. Distinct from `fileNotFound` (which never reaches the
    /// asset loader) so the user gets an actionable "re-import" message instead
    /// of AVFoundation's opaque "The operation could not be completed."
    case corruptedFile

    var errorDescription: String? {
        switch self {
        case .invalidFileURL:
            return "Invalid audio file location"
        case .fileNotFound:
            return "Audio file not found. It may have been moved or deleted."
        case .permissionDenied:
            return "Permission denied to access audio file"
        case .playerInitializationFailed:
            return "Failed to initialize audio player"
        case .playbackError(let message):
            return "Playback error: \(message)"
        case .decodingError(let message):
            return "Audio decoding error: \(message)"
        case .corruptedFile:
            return "This audiobook’s file appears to be incomplete or damaged."
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .fileNotFound:
            return "Try re-importing the audiobook from your library"
        case .permissionDenied:
            return "Check file permissions or try importing the file again"
        case .corruptedFile:
            return "Try re-downloading or re-importing this audiobook"
        default:
            return "Try restarting the app or re-importing the audiobook"
        }
    }
}

@MainActor
class AudioManager: NSObject, ObservableObject {
    static let shared = AudioManager()

    private struct SleepTimerVolumeSnapshot {
        let effectiveVolume: Double
        let playerVolume: Float
    }

    @Published var currentAudiobook: Audiobook?
    @Published var currentPlayable: Playable?  // Generic playable content (audiobooks or episodes)
    @Published private(set) var playbackSections: [PlaybackSection] = []
    private var sectionLoadTask: Task<Void, Never>?
    private var sectionBookID: UUID?
    private var sectionDuration: TimeInterval = 0
    private var sectionLoadID = UUID()

    var currentPlaybackSection: PlaybackSection? {
        guard let index = PlaybackSectionTimeline.index(at: currentTime, in: playbackSections) else { return nil }
        return playbackSections[index]
    }

    private func clearPlaybackSections() {
        sectionLoadTask?.cancel()
        sectionLoadTask = nil
        sectionLoadID = UUID()
        sectionBookID = nil
        sectionDuration = 0
        playbackSections = []
    }

    private func preparePlaybackSections(for audiobook: Audiobook) {
        guard sectionBookID != audiobook.playableId || sectionDuration != duration else { return }
        clearPlaybackSections()
        sectionBookID = audiobook.playableId
        sectionDuration = duration
        let bookID = audiobook.playableId
        let loadID = sectionLoadID
        let bookDuration = duration
        // Chapters stored at import (Storyteller) are absolute and cover every part of a
        // multi-file book; file metadata would only describe each file on its own.
        let stored = audiobook.storedChapters
        if !stored.isEmpty {
            playbackSections = PlaybackSectionTimeline.build(duration: bookDuration, parts: [
                .init(start: 0, duration: bookDuration,
                      markers: stored.map { .init(time: $0.startTime, title: $0.title ?? "Untitled Chapter") })
            ])
            return
        }
        let sourceParts = audiobook.sortedSourceParts
        let sources: [(url: URL?, start: Double, duration: Double)] = sourceParts.isEmpty
            ? [((playerItem?.asset as? AVURLAsset)?.url ?? audiobook.fileURL, 0, bookDuration)]
            : sourceParts.map { part in
                let resolved = part.fileRelativePath.map { StorageService.shared.resolve(relativePath: $0) }
                let url = resolved.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? part.fileURL
                return (url, part.startTime, part.duration)
            }
        // Useful immediately, even on remote restoration before metadata has loaded.
        playbackSections = PlaybackSectionTimeline.build(duration: bookDuration, parts: sources.map {
            .init(start: $0.start, duration: $0.duration, markers: [])
        })
        sectionLoadTask = Task { [weak self] in
            guard let self else { return }
            var parts: [PlaybackSectionTimeline.Part] = []
            for source in sources {
                guard !Task.isCancelled else { return }
                let chapters = if let url = source.url, url.isFileURL { await self.loadChapters(for: url) } else { [ChapterInfo]() }
                parts.append(.init(start: source.start, duration: source.duration,
                                   markers: chapters.map { .init(time: $0.time, title: $0.title) }))
            }
            guard !Task.isCancelled, self.sectionLoadID == loadID,
                  self.currentAudiobook?.playableId == bookID else { return }
            self.playbackSections = PlaybackSectionTimeline.build(duration: bookDuration, parts: parts)
            MediaPlayerManager.shared.refreshAudiobookNowPlaying(force: true)
        }
    }

    @Published var isPlaying = false
    @Published var isBuffering = false
    private var _currentTime: TimeInterval = 0
    var currentTime: TimeInterval {
        get { _currentTime }
        set {
            // Only update if there's a meaningful change (>50ms)
            if abs(newValue - _currentTime) > 0.05 {
                _currentTime = newValue
                // Manually trigger objectWillChange to notify SwiftUI
                objectWillChange.send()
            }
        }
    }
    private var _duration: TimeInterval = 0
    var duration: TimeInterval {
        get { _duration }
        set {
            // Only update if there's a meaningful change
            if abs(newValue - _duration) > 0.1 {
                _duration = newValue
                objectWillChange.send()
            }
        }
    }
    @Published var playbackRate: Float = 1.0
    @Published var sleepTimerActive = false
    @Published var sleepTimerRemaining: TimeInterval = 0
    @Published var volume: Double = 1.0
    private var sleepTimerArmed: Bool = false
    private var sleepTimerArmedPlayableId: UUID?
    private var lastSleepTimerMinutes: Int = 0

    // Chapter caching
    private let chapterCache = ChapterCacheStore()
    
    // Volume fade-out properties
    private var sleepTimerVolumeSnapshot: SleepTimerVolumeSnapshot?
    private var isFadingOut: Bool = false
    private var fadeOutDuration: TimeInterval = 5.0 // 5 seconds
    private let sleepTimerFadeTickInterval: TimeInterval = 0.1
    private let sleepTimerExpiryRewindWindow: TimeInterval = 5.0
    private var sleepFadeTimer: Timer?
    private var sleepFadeStartDate: Date?

    // Resume-rewind tracking: set only on user-initiated pause, not system interruptions
    private var pauseTimestamp: Date?
 
    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var timeControlStatusObservation: NSKeyValueObservation?
    private var interruptionWasPlaying = false
    private var unexpectedPlayerPauseAt: Date?
    private var timeObserver: Any?
    private var sleepTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var lastMonotonicTime: TimeInterval = 0
    private var seekGraceUntil: Date? = nil
    private var currentSecurityScopedURL: URL? = nil
    private var currentSourceParts: [AudiobookSourcePart] = []
    private var currentSourcePartIndex: Int?
    private var currentSourcePartStartTime: TimeInterval = 0
    private var loadGeneration: UInt64 = 0
    /// The loaded item was already finished/played when it was loaded (a replay). Only then may
    /// saved progress make it in progress again; a manual Mark Played during playback must stick.
    private var loadedAsFinished = false
    private var pendingPlaybackInteractionId: UUID?
    private var playbackStartBaselineTime: TimeInterval = 0
    private var playRequested = false
    private var nowPlayingArtworkTask: Task<Void, Never>?
    private var stalledResumeRetried = false
    private var stalledResumeRecoveryTask: Task<Void, Never>?

    // MARK: Ad skipping (PP-2)
    /// Ad ranges that may be skipped for the loaded episode (empty when the marks do not fit the file).
    @Published private(set) var adSkipRanges: [AdRange] = []
    /// The most recent automatic skip, for the "Ad skipped · Undo" banner; clears itself.
    @Published private(set) var adSkipEvent: AdSkipEvent?
    /// Supplies the usable ranges for an episode and the loaded asset's duration.
    var adSkipRangesProvider: ((Episode, Double) -> [AdRange])?
    private var adSkip = AdSkipController()
    private var adSkipSeekInProgress = false
    private var adSkipEventClearTask: Task<Void, Never>?

    private func normalizedTimeline(for playable: Playable) -> (position: TimeInterval, duration: TimeInterval) {
        let rawDuration = playable.playableDuration
        let duration = rawDuration.isFinite && rawDuration > 0 ? rawDuration : 0

        let rawPosition = playable.playableCurrentTime
        guard rawPosition.isFinite && rawPosition > 0 else {
            return (0, duration)
        }

        if duration > 0 {
            return (min(rawPosition, duration), duration)
        }
        return (rawPosition, duration)
    }

    // Throttling helpers
    private var lastStateNotifyAt: TimeInterval = 0
    private var lastPersistedWholeSecond: Int = -1
    private let stateNotifyMinInterval: TimeInterval = 0.25 // 4 Hz notify cap
    private var lastSaveTime: Date = .distantPast
    private let saveThrottleInterval: TimeInterval = 5.0 // Save every 5 seconds instead of every second
    private var lastWatchTimeUpdateSent: TimeInterval = 0
    private let watchTimeUpdateThrottle: TimeInterval = 1.8 // Just under the 2s tick lane throttle

    // Event-driven state tracking to prevent unnecessary notifications
    private var lastNotifiedIsPlaying: Bool?
    private var lastNotifiedPlaybackRate: Float?
    private var lastNotifiedSleepTimerActive: Bool?
    private let remotePodcastStartupBufferDuration: TimeInterval = 2.0
    
    // Volume observation for system/AirPods volume changes
    private var volumeObserver: NSKeyValueObservation?
    private var suppressEpisodeProgressPersistence = false
    private var lastVolumeChangeTime: Date = Date()
    private let volumeChangeDebounce: TimeInterval = 0.1 // Debounce rapid volume changes

    // Preference: auto-resume after interruptions
    private var shouldAutoResumeAfterInterruption: Bool {
        UserDefaults.standard.object(forKey: "player_auto_resume") as? Bool ?? true
    }

    var currentSystemVolume: Double {
        max(0.0, min(1.0, Double(AVAudioSession.sharedInstance().outputVolume)))
    }

    var diagnosticEffectiveVolume: String {
        String(format: "%.0f%%", volume * 100)
    }

    var diagnosticSystemVolume: String {
        String(format: "%.0f%%", currentSystemVolume * 100)
    }

    var diagnosticPlayerVolume: String {
        String(format: "%.2f", Double(player?.volume ?? 0))
    }

    var hasPreparedPlayer: Bool {
        player != nil && playerItem != nil
    }

    override init() {
        super.init()
        #if DEBUG
        print("🎧 AudioManager init starting")
        #endif
        setupAudioSession()
        setupMediaPlayerIntegration()

        syncEffectiveVolumeFromPreferences()
        #if DEBUG
        print("🎧 AudioManager init complete")
        #endif
    }

    private func setupAudioSession() {
        setupAudioInterruptionHandling()
        do {
            try AudioSessionHelper.setupAudiobookSession(allowsLongForm: true, allowsAirPlay: true)
            setupVolumeObservation()
        } catch {
            #if DEBUG
            print("❌ Audio session setup failed: \(error.localizedDescription)")
            #endif
        }
    }
    
    private func setupAudioInterruptionHandling() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        #if DEBUG
        print("✅ Audio interruption handlers configured")
        #endif
    }
    
    private func setupVolumeObservation() {
        let audioSession = AVAudioSession.sharedInstance()
        volumeObserver = audioSession.observe(\.outputVolume, options: [.new, .old]) { [weak self] session, change in
            guard let self = self else { return }
            
            let newVolume = Double(session.outputVolume)
            let oldVolume = change.oldValue.map(Double.init) ?? self.volume
            
            let now = Date()
            guard now.timeIntervalSince(self.lastVolumeChangeTime) > self.volumeChangeDebounce else {
                return
            }
            self.lastVolumeChangeTime = now
            
            let difference = abs(newVolume - oldVolume)
            guard difference > 0.01 else { return }
            
            #if DEBUG
            print("🔊 System volume changed: \(String(format: "%.2f", oldVolume)) → \(String(format: "%.2f", newVolume))")
            #endif
            
            Task { @MainActor [weak self] in
                guard let self else { return }
                let systemVolume = max(0.0, min(1.0, newVolume))
                
                if abs(self.volume - systemVolume) > 0.001 {
                    self.volume = systemVolume
                    UserDefaults.standard.set(systemVolume, forKey: "phone_player_volume")
                    
                    if self.sleepTimerActive {
                        if self.isFadingOut {
                            self.cancelSleepFadeOutAndCaptureCurrentVolume()
                        } else {
                            self.sleepTimerVolumeSnapshot = self.captureSleepTimerVolumeSnapshot()
                        }
                    }
                    
                    self.throttledNotifyStateChange(force: true)
                    #if DEBUG
                    print("📡 System volume changed to \(String(format: "%.2f", systemVolume))")
                    #endif
                }
            }
        }
        
        #if DEBUG
        print("✅ Volume observation configured for system volume changes")
        #endif
    }
    
    @objc nonisolated private func handleInterruption(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self._handleInterruption(notification)
        }
    }

    private func syncEffectiveVolumeFromPreferences() {
        let systemVolume = Double(AVAudioSession.sharedInstance().outputVolume)
        volume = systemVolume
        #if DEBUG
        print("📱 Initialized volume: system=\(String(format: "%.2f", systemVolume))")
        #endif
    }

    private func applyStoredVolumeMode(to player: AVPlayer?) {
        player?.volume = 1.0
        #if DEBUG
        print("📱 Player initialized with volume: 1.0 (system volume controls output)")
        #endif
    }

    private func _handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let interruptionTypeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let interruptionType = AVAudioSession.InterruptionType(rawValue: interruptionTypeValue) else {
            return
        }
        
        switch interruptionType {
        case .began:
            #if DEBUG
            print("🔇 Audio interruption began")
            #endif
            // AVPlayer can transition to paused before this notification reaches the
            // main actor. Keep that recent state for the matching .ended event.
            let recentlyPausedBySystem = unexpectedPlayerPauseAt.map {
                Date().timeIntervalSince($0) < 2
            } ?? false
            interruptionWasPlaying = isPlaying || recentlyPausedBySystem
            unexpectedPlayerPauseAt = nil
            if isPlaying { pause(dueToSystemEvent: true) }
            
        case .ended:
            #if DEBUG
            print("🔊 Audio interruption ended")
            #endif
            var shouldResume = false
            
            if let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt {
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                shouldResume = interruptionWasPlaying && options.contains(.shouldResume) && shouldAutoResumeAfterInterruption
                if shouldResume {
                    #if DEBUG
                    print("▶️ Auto-resuming playback after interruption")
                    #endif
                }
            }
            interruptionWasPlaying = false
            
            if shouldResume {
                play()
            }
            
        @unknown default:
            break
        }
    }

    private func observePlaybackState(of player: AVPlayer) {
        timeControlStatusObservation?.invalidate()
        let observedItem = player.currentItem
        timeControlStatusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player === observedPlayer,
                      self.playerItem === observedItem else { return }
                switch observedPlayer.timeControlStatus {
                case .paused where self.isPlaying:
                    self.unexpectedPlayerPauseAt = Date()
                    self.pause(dueToSystemEvent: true)
                case .playing:
                    self.unexpectedPlayerPauseAt = nil
                    if !self.isPlaying {
                        self.isPlaying = true
                        if self.currentAudiobook == nil, let playable = self.currentPlayable {
                            self.updateNowPlayingForPlayable(playable)
                        }
                        self.throttledNotifyStateChange(force: true)
                    }
                default:
                    // Waiting to play is a transient buffering state, not a pause.
                    break
                }
            }
        }
    }
    
    @objc nonisolated private func handleRouteChange(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self._handleRouteChange(notification)
        }
    }

    private func _handleRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }
        
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "unknown"
        
        switch reason {
        case .oldDeviceUnavailable:
            interruptionWasPlaying = false
            unexpectedPlayerPauseAt = nil
            #if DEBUG
            print("🎧 Audio device disconnected (\(route))")
            #endif
            if isPlaying { pause() }
        case .newDeviceAvailable:
            #if DEBUG
            print("🎧 New audio device connected (\(route))")
            #endif
        default:
            #if DEBUG
            print("🔄 Audio route changed (\(route)): \(reason.rawValue)")
            #endif
        }
    }

    private func setupMediaPlayerIntegration() {
        _ = MediaPlayerManager.shared
        UIApplication.shared.beginReceivingRemoteControlEvents()
    }

    // MARK: - Loading

    func loadAudiobook(_ audiobook: Audiobook, startFromBeginning: Bool = false) async -> Result<Void, AudioError> {
        // Increment load generation to invalidate any in-flight async loads
        loadGeneration &+= 1
        let capturedGeneration = loadGeneration

        let sourceParts = audiobook.sortedSourceParts
        if !sourceParts.isEmpty {
            return await loadMultipartAudiobook(
                audiobook,
                sourceParts: sourceParts,
                targetTime: startFromBeginning ? 0 : audiobook.currentTime,
                capturedGeneration: capturedGeneration,
                autoPlayAfterLoad: false,
                startFromBeginning: startFromBeginning
            )
        }

        // Quick validation: check for fileURL before any I/O
        guard let fileURL = audiobook.fileURL else {
            return .failure(.invalidFileURL)
        }

        // Capture bookmark data if available (cheap - just reading from memory)
        let bookmarkData = audiobook.securityBookmark
        let audiobookID = audiobook.id

        // Prefer local mirror if available (quick path check only - no file system access)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let previousSecurityScopedURL = currentSecurityScopedURL
        let previousPlayable = currentPlayable
        let previousAudiobook = currentAudiobook

        var preferredURL: URL?
        if let rel = (audiobook.value(forKey: "localMirrorRelativePath") as? String), !rel.isEmpty {
            preferredURL = appSupport.appendingPathComponent(rel)
        }
        let resolution: AudiobookSourceResolution
        do {
            resolution = try await resolveAudiobookSource(
                fileURL: fileURL,
                bookmarkData: bookmarkData,
                preferredURL: preferredURL,
                appSupportURL: appSupport,
                documentsURL: docs
            )
        } catch let error as AudioError {
            return .failure(error)
        } catch {
            return .failure(.playbackError(error.localizedDescription))
        }

        let asset = AVURLAsset(url: resolution.effectiveURL)

        do {
            let (loadedAsset, duration) = try await loadAssetAsync(asset)
            let playerItem = AVPlayerItem(asset: loadedAsset)

            guard loadGeneration == capturedGeneration else {
                resolution.releaseIfNeeded()
                #if DEBUG
                print("🔄 Audiobook load superseded by newer request - aborting")
                #endif
                return .failure(.playbackError("Audiobook load superseded by a newer request"))
            }

            if previousSecurityScopedURL == resolution.retainedSecurityScopedURL {
                resolution.releaseIfNeeded()
                currentSecurityScopedURL = previousSecurityScopedURL
            } else if let oldSecurityURL = previousSecurityScopedURL,
                      oldSecurityURL != resolution.retainedSecurityScopedURL {
                oldSecurityURL.stopAccessingSecurityScopedResource()
                #if DEBUG
                print("🔒 Stopped previous security-scoped resource access")
                #endif
                currentSecurityScopedURL = resolution.retainedSecurityScopedURL
            } else {
                currentSecurityScopedURL = resolution.retainedSecurityScopedURL
            }
            clearSleepTimerSessionForPlayableTransition(to: audiobook.playableId)
            currentSourceParts = []
            currentSourcePartIndex = nil
            currentSourcePartStartTime = 0
            suppressEpisodeProgressPersistence = false

            setupPlayer(with: playerItem, duration: duration, audiobook: audiobook,
                        restorePositionOverride: startFromBeginning ? 0 : nil)
            MediaPlayerManager.shared.refreshSkipIntervals(forward: skipForwardInterval, backward: skipBackwardInterval)
            startBackgroundMirrorIfNeeded(
                audiobook: audiobook,
                audiobookID: audiobookID,
                effectiveURL: resolution.effectiveURL,
                appSupportURL: appSupport,
                documentsURL: docs
            )
            return .success(())
        } catch let error as AudioError {
            resolution.releaseIfNeeded()
            currentPlayable = previousPlayable
            currentAudiobook = previousAudiobook
            currentSecurityScopedURL = previousSecurityScopedURL
            #if DEBUG
            print("❌ Asset loading failed: \(error.localizedDescription)")
            #endif
            return .failure(error)
        } catch {
            resolution.releaseIfNeeded()
            currentPlayable = previousPlayable
            currentAudiobook = previousAudiobook
            currentSecurityScopedURL = previousSecurityScopedURL
            let nsError = error as NSError
            logAudio.error("❌ Audiobook load failed for \(audiobook.title ?? "audiobook"): \(nsError.domain)#\(nsError.code) (\(nsError.localizedDescription))")
            return .failure(.playbackError(error.localizedDescription))
        }
    }

    private func loadMultipartAudiobook(
        _ audiobook: Audiobook,
        sourceParts: [AudiobookSourcePart],
        targetTime: TimeInterval,
        capturedGeneration: UInt64,
        autoPlayAfterLoad: Bool,
        startFromBeginning: Bool = false
    ) async -> Result<Void, AudioError> {
        guard let partContext = sourcePartContext(for: audiobook, sourceParts: sourceParts, targetTime: targetTime) else {
            // A source part could not be resolved to an on-disk file — a segment
            // is missing (interrupted/incomplete import). Surface the actionable
            // "re-import" message rather than the opaque "invalid file location".
            logAudio.error("❌ Multipart source part missing for \(audiobook.title ?? "audiobook"): \(sourceParts.count) part(s), none resolved to an existing file at target \(String(format: "%.1f", targetTime))s")
            return .failure(.fileNotFound)
        }

        let asset = AVURLAsset(url: partContext.url)
        do {
            let (loadedAsset, partDuration) = try await loadAssetAsync(asset)
            let playerItem = AVPlayerItem(asset: loadedAsset)

            guard loadGeneration == capturedGeneration else {
                #if DEBUG
                print("🔄 Multipart audiobook load superseded by newer request - aborting")
                #endif
                return .failure(.playbackError("Audiobook load superseded by a newer request"))
            }

            currentSecurityScopedURL?.stopAccessingSecurityScopedResource()
            currentSecurityScopedURL = nil
            clearSleepTimerSessionForPlayableTransition(to: audiobook.playableId)
            currentSourceParts = sourceParts
            currentSourcePartIndex = partContext.index
            currentSourcePartStartTime = partContext.part.startTime
            suppressEpisodeProgressPersistence = false

            setupPlayer(
                with: playerItem,
                duration: partDuration,
                audiobook: audiobook,
                sourcePartStartTime: partContext.part.startTime,
                sourcePartLocalOffset: partContext.localOffset,
                totalDurationOverride: audiobook.duration,
                restorePositionOverride: startFromBeginning ? 0 : nil
            )
            MediaPlayerManager.shared.refreshSkipIntervals(forward: skipForwardInterval, backward: skipBackwardInterval)

            if autoPlayAfterLoad {
                play()
            }
            return .success(())
        } catch let error as AudioError {
            #if DEBUG
            print("❌ Multipart asset loading failed: \(error.localizedDescription)")
            #endif
            return .failure(error)
        } catch {
            let nsError = error as NSError
            logAudio.error("❌ Multipart audiobook load failed for \(audiobook.title ?? "audiobook"): \(nsError.domain)#\(nsError.code) (\(nsError.localizedDescription))")
            return .failure(.playbackError(error.localizedDescription))
        }
    }

    // MARK: - Generic Playable Loading (Podcasts + Audiobooks)

    /// Load any Playable content (audiobook or podcast episode)
    func loadPlayable(_ playable: Playable, recoveryReload: Bool = false) async -> Result<Void, AudioError> {
        #if DEBUG
        print("🎵 Loading playable: \(playable.playableTitle) (type: \(playable.playableType.rawValue))")
        #endif

        // Increment load generation to invalidate any in-flight async loads
        loadGeneration &+= 1
        if !recoveryReload {
            loadedAsFinished = (playable as? Audiobook)?.isCompleted == true || (playable as? Episode)?.isPlayed == true
        }

        // Defer currentPlayable assignment until after successful load
        suppressEpisodeProgressPersistence = false

        // Determine source URL
        var sourceURL: URL?
        if let localURL = playable.playableFileURL {
            // Play from local file
            sourceURL = localURL
            if let episode = playable as? Episode, let episodeId = episode.id {
                #if DEBUG
                print("📁 Playing from local file: \(localURL.lastPathComponent) (episodeId: \(episodeId.uuidString))")
                #endif
            } else {
                #if DEBUG
                print("📁 Playing from local file: \(localURL.lastPathComponent)")
                #endif
            }
        } else if let streamURL = playable.playableStreamURL {
            // Stream from remote URL
            sourceURL = streamURL
            #if DEBUG
            print("🌐 Streaming from: \(streamURL.absoluteString)")
            #endif
        } else {
            #if DEBUG
            print("❌ No playable source available for: \(playable.playableTitle)")
            #endif
            return .failure(.invalidFileURL)
        }

        guard let url = sourceURL else {
            #if DEBUG
            print("❌ URL resolution failed for: \(playable.playableTitle)")
            #endif
            return .failure(.invalidFileURL)
        }

        // If it's an audiobook, use the existing flow
        if let audiobook = playable as? Audiobook {
            return await loadAudiobook(audiobook)
        }

        // For podcast episodes, prepare streaming/local playback
        let result = preparePlayablePlayback(from: url, playable: playable, recoveryReload: recoveryReload)

        if case .success = result {
            // Elevate this episode to the front of the Watch sync queue so user-initiated
            // playback is prioritized over auto-synced episodes waiting in the background.
            if let episode = playable as? Episode {
                Task { @MainActor in
                    WatchSyncCoordinator.shared.prioritizeEpisodeTransfer(for: episode)
                }
            }
        }

        return result
    }

    private struct AudiobookSourceResolution {
        let effectiveURL: URL
        let retainedSecurityScopedURL: URL?

        func releaseIfNeeded() {
            retainedSecurityScopedURL?.stopAccessingSecurityScopedResource()
        }
    }

    private struct SourcePartPlaybackContext {
        let part: AudiobookSourcePart
        let index: Int
        let url: URL
        let localOffset: TimeInterval
    }

    private func sourcePartContext(
        for audiobook: Audiobook,
        sourceParts: [AudiobookSourcePart],
        targetTime: TimeInterval
    ) -> SourcePartPlaybackContext? {
        let clampedTarget = max(0, min(targetTime, max(audiobook.duration - 0.1, 0)))
        let selectedIndex = sourceParts.firstIndex { part in
            let start = part.startTime
            let end = start + max(part.duration, 0)
            return clampedTarget >= start && clampedTarget < end
        } ?? max(sourceParts.count - 1, 0)

        guard sourceParts.indices.contains(selectedIndex) else { return nil }
        let part = sourceParts[selectedIndex]
        let resolvedURL: URL?
        if let relative = part.fileRelativePath, !relative.isEmpty {
            let candidate = StorageService.shared.resolve(relativePath: relative)
            resolvedURL = FileManager.default.fileExists(atPath: candidate.path) ? candidate : part.fileURL
        } else {
            resolvedURL = part.fileURL
        }

        guard let url = resolvedURL,
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }

        return SourcePartPlaybackContext(
            part: part,
            index: selectedIndex,
            url: url,
            localOffset: max(0, clampedTarget - part.startTime)
        )
    }

    nonisolated private func resolveAudiobookSource(
        fileURL: URL,
        bookmarkData: Data?,
        preferredURL: URL?,
        appSupportURL: URL,
        documentsURL: URL
    ) async throws -> AudiobookSourceResolution {
        try await Task.detached(priority: .userInitiated) {
            var effectiveURL = fileURL
            var retainedSecurityScopedURL: URL?

            if let preferredURL, FileManager.default.fileExists(atPath: preferredURL.path) {
                #if DEBUG
                print("✅ Using local mirror: \(preferredURL.lastPathComponent)")
                #endif
                return AudiobookSourceResolution(effectiveURL: preferredURL, retainedSecurityScopedURL: nil)
            }

            // If fileURL already points inside the sandbox, use it directly — no bookmark needed.
            let isFileURLInSandbox =
                fileURL.path.hasPrefix(documentsURL.path) ||
                fileURL.path.hasPrefix(appSupportURL.path)
            if isFileURLInSandbox, FileManager.default.fileExists(atPath: fileURL.path) {
                #if DEBUG
                print("✅ Using sandbox fileURL directly: \(fileURL.lastPathComponent)")
                #endif
                return AudiobookSourceResolution(effectiveURL: fileURL, retainedSecurityScopedURL: nil)
            }

            if let bookmarkData {
                do {
                    var isStale = false
                    let resolvedURL = try URL(
                        resolvingBookmarkData: bookmarkData,
                        options: [],
                        relativeTo: nil,
                        bookmarkDataIsStale: &isStale
                    )
                    let hasAccess = resolvedURL.startAccessingSecurityScopedResource()
                    #if DEBUG
                    print("📚 Resolved security bookmark - stale: \(isStale), access: \(hasAccess)")
                    #endif
                    if hasAccess {
                        effectiveURL = resolvedURL
                        retainedSecurityScopedURL = resolvedURL
                    }
                } catch {
                    #if DEBUG
                    print("❌ Security bookmark resolution error: \(error.localizedDescription)")
                    #endif
                }
            }

            if retainedSecurityScopedURL == nil {
                let hasDirectAccess = fileURL.startAccessingSecurityScopedResource()
                #if DEBUG
                print("📁 Direct file access attempt: \(hasDirectAccess)")
                #endif
                if hasDirectAccess {
                    retainedSecurityScopedURL = fileURL
                }
            }

            guard FileManager.default.fileExists(atPath: effectiveURL.path) else {
                retainedSecurityScopedURL?.stopAccessingSecurityScopedResource()
                throw AudioError.fileNotFound
            }

            guard FileManager.default.isReadableFile(atPath: effectiveURL.path) else {
                retainedSecurityScopedURL?.stopAccessingSecurityScopedResource()
                throw AudioError.permissionDenied
            }

            let isInsideSandbox =
                effectiveURL.path.hasPrefix(documentsURL.path) ||
                effectiveURL.path.hasPrefix(appSupportURL.path)
            if isInsideSandbox, retainedSecurityScopedURL == fileURL {
                retainedSecurityScopedURL?.stopAccessingSecurityScopedResource()
                retainedSecurityScopedURL = nil
            }

            return AudiobookSourceResolution(
                effectiveURL: effectiveURL,
                retainedSecurityScopedURL: retainedSecurityScopedURL
            )
        }.value
    }

    private func startBackgroundMirrorIfNeeded(
        audiobook: Audiobook,
        audiobookID: UUID?,
        effectiveURL: URL,
        appSupportURL: URL,
        documentsURL: URL
    ) {
        guard let audiobookID else { return }

        let isExternal = !effectiveURL.path.hasPrefix(documentsURL.path) &&
            !effectiveURL.path.hasPrefix(appSupportURL.path)
        guard isExternal else { return }

        Task.detached { [weak audiobook] in
            guard let audiobook else { return }

            let directory = appSupportURL.appendingPathComponent("Audiobooks").appendingPathComponent(audiobookID.uuidString)
            let ext = effectiveURL.pathExtension.isEmpty ? "dat" : effectiveURL.pathExtension
            let destinationURL = directory.appendingPathComponent("original.\(ext)")

            do {
                if !FileManager.default.fileExists(atPath: destinationURL.path) {
                    try FileManager.default.createDirectory(
                        at: destinationURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try FileManager.default.copyItem(at: effectiveURL, to: destinationURL)
                }

                let basePath = appSupportURL.path
                let destinationPath = destinationURL.path
                guard destinationPath.hasPrefix(basePath) else { return }

                let start = destinationPath.index(destinationPath.startIndex, offsetBy: basePath.count)
                let relativePath = String(destinationPath[start...].trimmingCharacters(in: CharacterSet(charactersIn: "/")))

                Task { @MainActor in
                    audiobook.setValue(relativePath, forKey: "localMirrorRelativePath")
                    do { try audiobook.managedObjectContext?.save() } catch { logAudio.error("Core Data save failed: \(error)") }
                }
            } catch {
                #if DEBUG
                print("⚠️ Mirror copy failed: \(error.localizedDescription)")
                #endif
            }
        }
    }

    private func preparePlayablePlayback(from url: URL, playable: Playable, recoveryReload: Bool = false) -> Result<Void, AudioError> {
        // Remove previous time observer
        if let obs = timeObserver, let player = player {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }

        // Remove observers for the previous playerItem before replacing.
        if let oldItem = self.playerItem {
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: oldItem)
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemFailedToPlayToEndTime, object: oldItem)
        }
        // Clear stale Combine cancellables
        cancellables.removeAll()

        let isRemotePodcastStream = !url.isFileURL

        // Create player item
        let asset = AVURLAsset(url: url)
        let playerItem = AVPlayerItem(asset: asset)
        if isRemotePodcastStream {
            playerItem.preferredForwardBufferDuration = remotePodcastStartupBufferDuration
        } else {
            playerItem.preferredForwardBufferDuration = 0
        }
        self.playerItem = playerItem

        // Create or replace player
        if let existing = self.player {
            existing.replaceCurrentItem(with: playerItem)
        } else {
            self.player = AVPlayer(playerItem: playerItem)
        }

        guard let player = self.player else {
            return .failure(.playerInitializationFailed)
        }
        observePlaybackState(of: player)
        interruptionWasPlaying = false
        unexpectedPlayerPauseAt = nil

        applyStoredVolumeMode(to: player)
        configureStartupBuffering(for: player, isRemotePodcastStream: isRemotePodcastStream)
        clearSleepTimerSessionForPlayableTransition(to: playable.playableId)
        if !recoveryReload {
            playRequested = false
            stalledResumeRetried = false
            stalledResumeRecoveryTask?.cancel()
            stalledResumeRecoveryTask = nil
        }
        let initialTimeline = normalizedTimeline(for: playable)
        currentTime = initialTimeline.position
        duration = initialTimeline.duration
        lastMonotonicTime = initialTimeline.position
        seekGraceUntil = Date().addingTimeInterval(2.0)
        clearPlaybackSections()
        currentAudiobook = nil
        clearAdSkip()
        currentPlayable = playable
        applyStoredPlaybackRate(for: playable)
        currentSourceParts = []
        currentSourcePartIndex = nil
        currentSourcePartStartTime = 0
        MediaPlayerManager.shared.refreshSkipIntervals(forward: skipForwardInterval, backward: skipBackwardInterval)
        PlaybackRestorationCoordinator.shared.persist(playable: playable, position: initialTimeline.position)

        // Load paused — callers use play() to start playback explicitly
        player.pause()
        player.rate = 0
        isPlaying = false

        NotificationCenter.default.addObserver(self, selector: #selector(self.itemDidFinish(_:)), name: .AVPlayerItemDidPlayToEndTime, object: playerItem)
        NotificationCenter.default.addObserver(self, selector: #selector(self.playerItemFailed(_:)), name: .AVPlayerItemFailedToPlayToEndTime, object: playerItem)

        // Restore playback position
        let startTime = CMTime(seconds: initialTimeline.position, preferredTimescale: 600)
        player.seek(to: startTime)
        updateNowPlayingForPlayable(playable)
        throttledNotifyStateChange(force: true)

        // Set up time observation - standardized 0.2s interval for consistency (matches audiobook setupPlayer)
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self else { return }
            self.currentTime = time.seconds
            if self.isPlaying && time.seconds >= 0 {
                self.markAudioStartedIfNeeded()
            }
            if self.adSkip.hasRanges { self.handleAdSkipTick(time.seconds) }

            if self.suppressEpisodeProgressPersistence {
                return
            }

            if self.markEpisodeAsPlayedIfThresholdMet(currentTime: time.seconds, duration: self.duration) {
                return
            }

            // Update in-memory position every tick
            if var playable = self.currentPlayable {
                playable.playableCurrentTime = time.seconds

                // Throttle Core Data saves to every 5 seconds using background context
                let now = Date()
                if now.timeIntervalSince(self.lastSaveTime) >= self.saveThrottleInterval {
                    self.lastSaveTime = now
                    let progressTimestamp = now.timeIntervalSince1970
                    let objectID = (playable as? NSManagedObject)?.objectID
                    let currentTime = time.seconds
                    let playableID = playable.playableId
                    let whilePlaying = self.isPlaying && self.loadedAsFinished
                    if let objectID = objectID {
                        let backgroundContext = PersistenceController.shared.makeBackgroundContext(name: "playbackPositionSave")
                        backgroundContext.perform {
                            if let bgObject = try? backgroundContext.existingObject(with: objectID) as? Episode {
                                PlaybackReplayPolicy.applyPlaybackPosition(currentTime, to: bgObject, whilePlaying: whilePlaying)
                                do { try backgroundContext.save() } catch { logAudio.error("Core Data save failed: \(error)") }
                            }
                        }
                        WatchConnectivityManager.recordEpisodeProgressTimestamp(for: playableID, at: progressTimestamp)
                        PlaybackRestorationCoordinator.shared.persist(
                            playable: playable,
                            position: currentTime,
                            updatedAt: progressTimestamp
                        )
                        NotificationCenter.default.post(name: .playbackPositionDidPersist, object: nil)
                        SmartPlaylistInvalidationCenter.notifyFromAnyThread(.episodePlaybackProgress)
                    }
                }
            }
        }

        // Observe player item status
        let loadedPlayableId = playable.playableId
        let loadedGeneration = loadGeneration
        playerItem.publisher(for: \.status)
            .sink { [weak self] status in
                guard let self = self else { return }
                if status == .readyToPlay {
                    AppLog.diagnostic("playback", level: .info, "gen=\(loadedGeneration) item=\(loadedPlayableId.uuidString.prefix(8)) ready_to_play")
                    let loadedDuration = playerItem.duration.seconds
                    if loadedDuration.isFinite && loadedDuration > 0 {
                        self.duration = loadedDuration
                    } else if self.duration <= 0 {
                        self.duration = self.normalizedTimeline(for: playable).duration
                    }
                    if self.currentPlayable?.playableId == loadedPlayableId { self.refreshAdSkipRanges() }
                    if self.playRequested, self.currentPlayable?.playableId == loadedPlayableId {
                        self.player?.play()
                        self.player?.rate = self.playbackRate
                    }
                    PerformanceLogger.shared.recordPodcastStartupStage(
                        "player_item_ready_to_play",
                        playableId: self.currentPlayable?.playableId
                    )
                    ItemSwitchTiming.shared.ready(loadedPlayableId, success: true)
                    #if DEBUG
                    print("✅ Playable ready: duration = \(self.duration)s")
                    #endif
                } else if status == .failed {
                    let error = playerItem.error as NSError?
                    AppLog.diagnostic("playback", level: .info, "gen=\(loadedGeneration) item=\(loadedPlayableId.uuidString.prefix(8)) failed domain=\(error?.domain ?? "unknown") code=\(error?.code ?? 0)")
                    PerformanceLogger.shared.recordPodcastStartupStage(
                        "player_item_failed",
                        playableId: self.currentPlayable?.playableId
                    )
                    ItemSwitchTiming.shared.ready(loadedPlayableId, success: false)
                    #if DEBUG
                    print("❌ Playable failed to load: \(playerItem.error?.localizedDescription ?? "Unknown error")")
                    #endif
                }
            }
            .store(in: &cancellables)

        // Only a remote stream can actually stall. A local file briefly reports
        // isPlaybackLikelyToKeepUp == false while it is still paused/priming,
        // which would surface a bogus "Buffering..." overlay on offline content.
        if isRemotePodcastStream {
            observeBufferingState(for: playerItem)
        } else {
            isBuffering = false
        }

        #if DEBUG
        print("✅ Playable loaded successfully: \(playable.playableTitle)")
        #endif
        return .success(())
    }

    private func observeBufferingState(for item: AVPlayerItem) {
        item.publisher(for: \.isPlaybackBufferEmpty)
            .sink { [weak self] bufferEmpty in
                guard let self = self else { return }
                let likelyToKeepUp = item.isPlaybackLikelyToKeepUp
                self.updateBufferingState(isBuffering: bufferEmpty || !likelyToKeepUp)
            }
            .store(in: &cancellables)

        item.publisher(for: \.isPlaybackLikelyToKeepUp)
            .sink { [weak self] likelyToKeepUp in
                guard let self = self else { return }
                let bufferEmpty = item.isPlaybackBufferEmpty
                self.updateBufferingState(isBuffering: bufferEmpty || !likelyToKeepUp)
            }
            .store(in: &cancellables)
    }

    private func updateBufferingState(isBuffering: Bool) {
        if self.isBuffering != isBuffering {
            self.isBuffering = isBuffering
            AppLog.diagnostic("playback", level: .info, "gen=\(loadGeneration) item=\(currentPlayable?.playableId.uuidString.prefix(8) ?? "none") buffering=\(isBuffering)")
            let stageName = isBuffering ? "buffering_started" : "buffering_ended"
            PerformanceLogger.shared.recordPodcastStartupStage(stageName, playableId: currentPlayable?.playableId)
        }
    }

    private func configureStartupBuffering(for player: AVPlayer, isRemotePodcastStream: Bool) {
        player.automaticallyWaitsToMinimizeStalling = !isRemotePodcastStream
    }

    private func updateNowPlayingForPlayable(_ playable: Playable) {
        if currentAudiobook != nil {
            MediaPlayerManager.shared.refreshAudiobookNowPlaying(force: true)
            return
        }
        nowPlayingArtworkTask?.cancel()

        let isCurrentPlayable = currentPlayable?.playableId == playable.playableId
        let timeline = normalizedTimeline(for: playable)
        let elapsed = isCurrentPlayable ? currentTime : timeline.position
        let playbackDuration = isCurrentPlayable && duration > 0 ? duration : timeline.duration
        MediaPlayerManager.shared.setSystemPlaybackTimeline(SystemPlaybackTimeline(
            playableID: playable.playableId,
            section: PlaybackSection(start: 0, end: max(0, playbackDuration), title: "", kind: .item)
        ))
        var nowPlayingInfo: [String: Any] = [
            MPMediaItemPropertyTitle: playable.playableTitle,
            MPMediaItemPropertyPlaybackDuration: playbackDuration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackRate) : 0.0,
            MPMediaItemPropertyMediaType: playable.playableType.mediaType
        ]

        if playbackDuration > 0 {
            nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackProgress] = min(max(elapsed / playbackDuration, 0), 1)
        }

        if let episode = playable as? Episode {
            let podcastTitle = episode.podcast?.title ?? playable.playableAuthor
            if let podcastTitle, !podcastTitle.isEmpty {
                nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = podcastTitle
            }
            if let podcastAuthor = episode.podcast?.author, !podcastAuthor.isEmpty {
                nowPlayingInfo[MPMediaItemPropertyArtist] = podcastAuthor
                nowPlayingInfo[MPMediaItemPropertyAlbumArtist] = podcastAuthor
            } else if let author = playable.playableAuthor, !author.isEmpty {
                nowPlayingInfo[MPMediaItemPropertyArtist] = author
            }
        } else {
            if let author = playable.playableAuthor, !author.isEmpty {
                nowPlayingInfo[MPMediaItemPropertyArtist] = author
                nowPlayingInfo[MPMediaItemPropertyAlbumArtist] = author
            }
            nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = playable.playableTitle
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        #if DEBUG
        print("🎵 Updated Now Playing metadata for: \(playable.playableTitle)")
        #endif

        scheduleNowPlayingArtworkUpdate(for: playable)
    }

    private func scheduleNowPlayingArtworkUpdate(for playable: Playable) {
        // Same rule as the in-app player: episode art when it differs from the show's,
        // otherwise (and while it loads, or if it fails) the show's art.
        guard let loader = PlayerArtworkLoader.forPlayable(playable) else { return }

        let playableId = playable.playableId
        let playableTitle = playable.playableTitle

        nowPlayingArtworkTask = Task { @MainActor [weak self] in
            await loader.load(onUpdate: { [weak self] image, _ in
                guard let self, !Task.isCancelled else { return }
                guard self.currentPlayable?.playableId == playableId else { return }
                guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }

                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                info[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                #if DEBUG
                print("🎵 Updated Now Playing artwork for: \(playableTitle)")
                #endif
                PerformanceLogger.shared.recordPodcastStartupStage(
                    "now_playing_artwork_updated",
                    playableId: playableId
                )
            })
        }
    }

    @discardableResult
    private func markEpisodeAsPlayedIfThresholdMet(currentTime: TimeInterval, duration: TimeInterval) -> Bool {
        guard let episode = currentPlayable as? Episode else { return false }
        guard PlaybackCompletionPolicy.isComplete(currentTime: currentTime, duration: duration) else { return false }

        episode.isPlayed = true
        episode.isNew = false
        episode.playedDate = Date()
        episode.currentTime = 0
        PersistenceController.shared.save()
        WatchConnectivityManager.recordEpisodeProgressTimestamp(for: episode.playableId)
        Task { @MainActor in
            PodcastDownloadManager.shared.handleEpisodesMarkedPlayed([episode])
            SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackCompleted)
        }
        suppressEpisodeProgressPersistence = true
        return true
    }

    // Prepare playback from already-resolved sandbox URL (no security bookmark needed)
    private func preparePlayback(from url: URL, audiobook: Audiobook) -> Result<Void, AudioError> {
        let capturedGeneration = loadGeneration
        clearSleepTimerSessionForPlayableTransition(to: audiobook.playableId)
        currentAudiobook = audiobook
        currentSourceParts = []
        currentSourcePartIndex = nil
        currentSourcePartStartTime = 0
        // Remove previous time observer
        if let obs = timeObserver, let player = player {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        let asset = AVURLAsset(url: url)
        Task.detached(priority: .userInitiated) { [weak self, capturedGeneration] in
            guard let self else { return }
            do {
                let (loadedAsset, dur) = try await self.loadAssetAsync(asset)
                // Create player item in background (this is the slow part on first open)
                let playerItem = AVPlayerItem(asset: loadedAsset)

                // Guard against race: if a newer load has started, abort this one
                guard await MainActor.run(body: { self.loadGeneration == capturedGeneration }) else {
                    #if DEBUG
                    print("🔄 Audiobook load superseded by newer request - aborting")
                    #endif
                    return
                }

                await self.setupPlayer(with: playerItem, duration: dur, audiobook: audiobook)
            } catch {
                #if DEBUG
                print("❌ Asset loading failed: \(error.localizedDescription)")
                #endif
            }
        }
        return .success(())
    }

    // Async helper that uses AVFoundation modern async loading
    @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
    nonisolated private func loadAssetAsync(_ asset: AVURLAsset) async throws -> (AVURLAsset, CMTime) {
        async let playable = asset.load(.isPlayable)
        async let protected = asset.load(.hasProtectedContent)
        async let duration = asset.load(.duration)
        async let tracks = asset.load(.tracks)
        let isPlayable: Bool
        let hasProtected: Bool
        let dur: CMTime
        let allTracks: [AVAssetTrack]
        do {
            (isPlayable, hasProtected, dur, allTracks) = try await (playable, protected, duration, tracks)
        } catch {
            // AVFoundation could not open the asset even though the file passed
            // the existence/readability checks — the file is almost certainly
            // truncated (interrupted download) or corrupted. Capture the raw
            // underlying error to the diagnostic log so the cause is visible on
            // the next occurrence, then surface an actionable message instead of
            // AVFoundation's opaque "The operation could not be completed."
            let nsError = error as NSError
            let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            let underlyingDesc = underlying.map { " underlying=\($0.domain)#\($0.code)" } ?? ""
            let fileSizeBytes = (try? FileManager.default.attributesOfItem(atPath: asset.url.path)[.size]) as? Int
            let fileSizeDesc = fileSizeBytes.map(String.init) ?? "unknown"
            logAudio.error("❌ Asset open failed for \(asset.url.lastPathComponent): \(nsError.domain)#\(nsError.code) (\(nsError.localizedDescription))\(underlyingDesc) fileSize=\(fileSizeDesc)")
            throw AudioError.corruptedFile
        }
        let audioTracks = allTracks.filter { $0.mediaType == .audio }
        
        #if DEBUG
        print("🎧 Asset is playable: \(isPlayable)")
        #endif
        #if DEBUG
        print("🎧 Asset has protected content: \(hasProtected)")
        #endif
        #if DEBUG
        print("🎧 Audio tracks count: \(audioTracks.count)")
        #endif
        if hasProtected {
            throw AudioError.playbackError("This audiobook is DRM-protected and cannot be played.")
        }
        if !isPlayable {
            throw AudioError.playbackError("Audio file is not playable")
        }
        if audioTracks.isEmpty {
            throw AudioError.decodingError("No audio tracks found in file")
        }
        return (asset, dur)
    }

    private func setupPlayer(
        with item: AVPlayerItem,
        duration: CMTime,
        audiobook: Audiobook,
        sourcePartStartTime: TimeInterval = 0,
        sourcePartLocalOffset: TimeInterval? = nil,
        totalDurationOverride: TimeInterval? = nil,
        restorePositionOverride: TimeInterval? = nil
    ) {
        // Reset monotonic guard for the new playback session
        lastMonotonicTime = 0
        seekGraceUntil = nil
        playRequested = false

        // Remove previous time observer from old player (mirrors preparePlayablePlayback cleanup)
        if let obs = timeObserver, let player = player {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }

        // Clear stale Combine subscribers from prior playback (podcast status/buffering observers)
        cancellables.removeAll()

        // Remove observers for the previous playerItem before replacing
        if let oldItem = self.playerItem {
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: oldItem)
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemFailedToPlayToEndTime, object: oldItem)
        }

        self.playerItem = item
        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = nil
        self.player = AVPlayer(playerItem: item)
        if let player = self.player {
            observePlaybackState(of: player)
        }
        interruptionWasPlaying = false
        unexpectedPlayerPauseAt = nil
        isPlaying = false
        item.preferredForwardBufferDuration = 0
        self.player?.automaticallyWaitsToMinimizeStalling = true

        // Audiobooks always play from an on-disk file, so there is nothing to
        // buffer. Clearing here matters because isBuffering is sticky: a stale
        // `true` from a previously loaded remote stream would otherwise keep the
        // "Buffering..." overlay pinned over a purely local book.
        isBuffering = false

        applyStoredVolumeMode(to: self.player)

        #if DEBUG
        print("🎬 PlayerItem status (initial): \(item.status.rawValue)")
        #endif
        if let urlAsset = item.asset as? AVURLAsset {
            #if DEBUG
            print("🎧 AVAsset URL: \(urlAsset.url)")
            #endif
        }
        #if DEBUG
        print("🎧 Asset duration: \(CMTimeGetSeconds(duration))")
        #endif

        NotificationCenter.default.addObserver(self, selector: #selector(self.itemDidFinish(_:)), name: .AVPlayerItemDidPlayToEndTime, object: item)
        NotificationCenter.default.addObserver(self, selector: #selector(self.playerItemFailed(_:)), name: .AVPlayerItemFailedToPlayToEndTime, object: item)

        // Publish the new playable's timeline and identity together, before any
        // observer can fire. Setting currentAudiobook/currentPlayable earlier let
        // the UI render the new book against the previous book's elapsed time.
        let playbackDuration = totalDurationOverride ?? CMTimeGetSeconds(duration)
        let normalizedDuration = playbackDuration.isFinite && playbackDuration > 0 ? playbackDuration : 0
        let rawRestorePosition = restorePositionOverride ?? audiobook.currentTime
        let restorePosition: TimeInterval
        if rawRestorePosition.isFinite && rawRestorePosition > 0 {
            restorePosition = normalizedDuration > 0 ? min(rawRestorePosition, normalizedDuration) : rawRestorePosition
        } else {
            restorePosition = 0
        }
        let localRestorePosition = sourcePartLocalOffset ?? max(0, restorePosition - sourcePartStartTime)

        self.duration = normalizedDuration
        self.currentTime = restorePosition
        self.lastMonotonicTime = restorePosition
        self.seekGraceUntil = Date().addingTimeInterval(2.0)
        self.currentAudiobook = audiobook
        clearAdSkip()
        self.currentPlayable = audiobook
        applyStoredPlaybackRate(for: audiobook)
        preparePlaybackSections(for: audiobook)
        MediaPlayerManager.shared.refreshAudiobookNowPlaying(force: true)

        timeObserver = player?.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] time in
            guard let self = self else { return }
            let actualTime = CMTimeGetSeconds(time)
            let timelineTime = actualTime + sourcePartStartTime
            if self.isPlaying && actualTime >= 0 {
                self.markAudioStartedIfNeeded()
            }

            let now = Date()
            let inSeekGrace = (self.seekGraceUntil.map { now < $0 } ?? false)
            let margin: TimeInterval = 0.5
            var acceptedTime = timelineTime
            if !inSeekGrace {
                if timelineTime + margin < self.lastMonotonicTime {
                    acceptedTime = self.lastMonotonicTime
                } else if timelineTime > self.lastMonotonicTime {
                    self.lastMonotonicTime = timelineTime
                }
            } else {
                self.lastMonotonicTime = timelineTime
            }

            if abs(self.currentTime - acceptedTime) > 0.05 {
                self.currentTime = acceptedTime
                MediaPlayerManager.shared.refreshAudiobookNowPlaying()

                // Persist playback position every 5 seconds (throttled to reduce Core Data overhead)
                // Note: We track lastPersistedWholeSecond separately to detect second boundaries for other purposes
                if let book = self.currentAudiobook {
                    let now = Date()
                    if now.timeIntervalSince(self.lastSaveTime) >= self.saveThrottleInterval {
                        self.lastSaveTime = now
                        let progressTimestamp = now.timeIntervalSince1970

                        // Update whole second tracker (used for other features, kept for compatibility)
                        let whole = Int(self.currentTime.rounded(.down))
                        self.lastPersistedWholeSecond = whole

                        // Use background context to avoid blocking main thread and prevent recursive saves
                        let backgroundContext = PersistenceController.shared.makeBackgroundContext(name: "playbackPositionSave")
                        let objectID = book.objectID
                        let currentTime = self.currentTime
                        let whilePlaying = self.isPlaying && self.loadedAsFinished

                        backgroundContext.perform {
                            if let backgroundBook = try? backgroundContext.existingObject(with: objectID) as? Audiobook {
                                PlaybackReplayPolicy.applyPlaybackPosition(currentTime, to: backgroundBook, whilePlaying: whilePlaying)
                                do { try backgroundContext.save() } catch { logAudio.error("Core Data save failed: \(error)") }
                            }
                        }
                        WatchConnectivityManager.recordAudiobookProgressTimestamp(for: book.playableId, at: progressTimestamp)
                        PlaybackRestorationCoordinator.shared.persist(
                            playable: book,
                            position: currentTime,
                            updatedAt: progressTimestamp
                        )
                        NotificationCenter.default.post(name: .playbackPositionDidPersist, object: nil)
                    }
                }

                // Send time updates to Watch, throttled at ~1.8s to match the 2s tick lane
                // No Task wrapper needed — this closure already runs on queue: .main
                let watchNow = Date().timeIntervalSince1970
                if (watchNow - self.lastWatchTimeUpdateSent) >= self.watchTimeUpdateThrottle,
                   WatchConnectivityManager.shared.canSendPlaybackUpdates {
                    self.lastWatchTimeUpdateSent = watchNow
                    WatchConnectivityManager.shared.sendTimeUpdate(currentTime: self.currentTime)
                }
            }
        }

        if restorePosition > 0 {
            let time = CMTime(seconds: localRestorePosition, preferredTimescale: 600)
            // Set seek grace before the seek so the time observer doesn't reject
            // the restored position via the monotonic guard during the seek.
            self.seekGraceUntil = Date().addingTimeInterval(3.0)
            self.player?.seek(to: time) { [weak self] completed in
                guard let self = self else { return }
                if completed {
                    self.lastMonotonicTime = restorePosition
                    self.seekGraceUntil = Date().addingTimeInterval(2.0)
                }
            }
        }

        PlaybackRestorationCoordinator.shared.persist(
            playable: audiobook, position: restorePositionOverride == nil ? audiobook.currentTime : restorePosition
        )
        throttledNotifyStateChange(force: true)
    }

    func play(interactionId: UUID? = nil) {
        interruptionWasPlaying = false
        unexpectedPlayerPauseAt = nil
        PerformanceLogger.shared.recordStage(interactionId, stageName: "audio_manager_play_start")
        PerformanceLogger.shared.recordPodcastStartupStage("audio_manager_play_start", playableId: currentPlayable?.playableId)

        guard let player = player else {
            #if DEBUG
            print("❌ No player available for playback")
            #endif
            PerformanceLogger.shared.endPodcastStartupJourney(
                for: currentPlayable?.playableId,
                finalStage: "play_failed_no_player"
            )
            PerformanceLogger.shared.endInteraction(interactionId)
            return
        }
        guard let playerItem = playerItem else {
            #if DEBUG
            print("❌ No player item available for playback")
            #endif
            PerformanceLogger.shared.endPodcastStartupJourney(
                for: currentPlayable?.playableId,
                finalStage: "play_failed_no_player_item"
            )
            PerformanceLogger.shared.endInteraction(interactionId)
            return
        }
        #if DEBUG
        print("▶️ Starting playback...")
        #endif
        #if DEBUG
        print("🎵 Current playable: \(currentPlayable?.playableTitle ?? "nil")")
        #endif
        if let asset = playerItem.asset as? AVURLAsset {
            #if DEBUG
            print("🎵 Player URL: \(asset.url.lastPathComponent)")
            #endif
        }
        #if DEBUG
        print("🎬 Player status: \(player.status.rawValue)")
        #endif
        #if DEBUG
        print("🎬 PlayerItem status: \(playerItem.status.rawValue)")
        #endif
        if playerItem.status == .failed {
            #if DEBUG
            print("❌ PlayerItem failed: \(playerItem.error?.localizedDescription ?? "Unknown error")")
            #endif
            PerformanceLogger.shared.endPodcastStartupJourney(
                for: currentPlayable?.playableId,
                finalStage: "play_failed_player_item"
            )
            PerformanceLogger.shared.endInteraction(interactionId)
            return
        }

        PerformanceLogger.shared.recordStage(interactionId, stageName: "validated_player_state")
        PerformanceLogger.shared.recordPodcastStartupStage("validated_player_state", playableId: currentPlayable?.playableId)

        // Optimistic update: set isPlaying immediately so the UI responds without
        // waiting for audio session setup and player.play() to complete.
        playRequested = true
        // Downloads in flight compete with a stream for bandwidth; log them so a slow start
        // can be told apart from a slow server (one 11.9 s start on build 29 had 3 running).
        let downloads = PodcastDownloadManager.shared
        let playingId = currentPlayable?.playableId
        let selfDownloading = playingId.map { downloads.activeDownloads[$0] != nil || downloads.queuedDownloads.contains($0) } ?? false
        AppLog.diagnostic("playback", level: .info, "gen=\(loadGeneration) item=\(playingId?.uuidString.prefix(8) ?? "none") play_requested local=\(currentPlayable?.playableFileURL != nil) downloads_active=\(downloads.activeDownloads.count) downloads_queued=\(downloads.queuedDownloads.count) item_downloading=\(selfDownloading)")
        isPlaying = true
        PerformanceLogger.shared.recordStage(interactionId, stageName: "published_is_playing_updated")
        PerformanceLogger.shared.recordPodcastStartupStage("published_is_playing_true", playableId: currentPlayable?.playableId)

        do {
            try AudioSessionHelper.setupAudiobookSession(allowsLongForm: true, allowsAirPlay: true)
            PerformanceLogger.shared.recordStage(interactionId, stageName: "audio_session_configured")
            PerformanceLogger.shared.recordPodcastStartupStage("audio_session_configured", playableId: currentPlayable?.playableId)
        } catch {
            #if DEBUG
            print("❌ Failed to configure audio session for playback: \(error.localizedDescription)")
            #endif
            isPlaying = false
            PerformanceLogger.shared.endPodcastStartupJourney(
                for: currentPlayable?.playableId,
                finalStage: "audio_session_configuration_failed"
            )
            PerformanceLogger.shared.endInteraction(interactionId)
            return
        }

        if SleepTimerMath.shouldRearm(
            armed: sleepTimerArmed,
            active: sleepTimerActive,
            lastMinutes: lastSleepTimerMinutes,
            armedPlayableId: sleepTimerArmedPlayableId,
            currentPlayableId: currentPlayable?.playableId
        ) {
            startSleepTimer(minutes: lastSleepTimerMinutes)
        }

        applyResumeRewindIfNeeded()

        player.defaultRate = playbackRate
        player.play()
        player.rate = playbackRate
        PerformanceLogger.shared.recordStage(interactionId, stageName: "avplayer_play_called")
        PerformanceLogger.shared.recordPodcastStartupStage("avplayer_play_called", playableId: currentPlayable?.playableId)
        pendingPlaybackInteractionId = interactionId

        // Rollback if the player item failed during play
        if playerItem.status == .failed {
            #if DEBUG
            print("❌ PlayerItem failed after play(): \(playerItem.error?.localizedDescription ?? "Unknown error")")
            #endif
            isPlaying = false
            player.pause()
            PerformanceLogger.shared.endPodcastStartupJourney(
                for: currentPlayable?.playableId,
                finalStage: "play_failed_after_avplayer_play"
            )
            PerformanceLogger.shared.endInteraction(interactionId)
            return
        }

        #if DEBUG
        print("▶️ Playback started with rate: \(playbackRate)")
        #endif
        if let currentPlayable {
            PlaybackRestorationCoordinator.shared.persist(playable: currentPlayable, position: currentTime)
        }

        throttledNotifyStateChange()
        scheduleDeferredPostPlayWork()

        let capturedGeneration = loadGeneration
        let capturedPlayableId = currentPlayable?.playableId
        let timeAtPlayCall = currentTime
        playbackStartBaselineTime = timeAtPlayCall
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }

            if interactionId != nil, self.pendingPlaybackInteractionId == interactionId {
                AppLog.diagnostic("playback", level: .info, "gen=\(capturedGeneration) item=\(capturedPlayableId?.uuidString.prefix(8) ?? "none") audio_start_timeout")
                PerformanceLogger.shared.recordStage(interactionId, stageName: "audio_output_start_timeout")
                PerformanceLogger.shared.recordPodcastStartupStage(
                    "audio_output_start_timeout",
                    playableId: self.currentPlayable?.playableId
                )
                PerformanceLogger.shared.endInteraction(interactionId, outcome: .timeout)
                self.pendingPlaybackInteractionId = nil
            }

            self.recoverFromStalledResumeIfNeeded(
                expectedGeneration: capturedGeneration,
                expectedPlayableId: capturedPlayableId,
                timeAtPlayCall: timeAtPlayCall
            )
        }
    }

    /// A resume can hand playback to a stale AVPlayerItem left over from before a long
    /// background period (e.g. a dead network resource loader). AVFoundation gives no error
    /// in that case — the item just sits waiting to play forever with isPlaying still true.
    /// If playback time genuinely never advanced 2s after play() was called, rebuild the
    /// player from the same playable's URL once and retry, instead of leaving the user stuck
    /// on "buffering" until they force-quit the app.
    private func recoverFromStalledResumeIfNeeded(
        expectedGeneration: UInt64,
        expectedPlayableId: UUID?,
        timeAtPlayCall: TimeInterval
    ) {
        guard loadGeneration == expectedGeneration else { return }
        guard isPlaying, !stalledResumeRetried else { return }
        guard let playable = currentPlayable, playable.playableId == expectedPlayableId else { return }
        // Audiobooks use a distinct load/setup path; scope recovery to the podcast
        // "reuse existing player on resume" path where this stall actually occurs.
        guard currentAudiobook == nil else { return }
        guard let item = playerItem, item.status == .readyToPlay else { return }
        guard item.isPlaybackLikelyToKeepUp else { return }
        // A manual seek during the wait window moves currentTime independently of
        // whether audio is flowing (including backward, which would otherwise look
        // like "never advanced"). Don't mistake that for a stall.
        let inSeekGrace = seekGraceUntil.map { Date() < $0 } ?? false
        guard !inSeekGrace else { return }
        // Playback time hasn't moved since play() was called 2s ago — audio never
        // actually started flowing, regardless of what isPlaying/buffer flags say.
        guard currentTime <= timeAtPlayCall + 0.05 else { return }

        stalledResumeRetried = true
        #if DEBUG
        print("⏱️ Resume stalled with no audio output after 2s — rebuilding player for \(playable.playableTitle)")
        #endif
        PerformanceLogger.shared.recordPodcastStartupStage("resume_stall_recovery_triggered", playableId: expectedPlayableId)

        let preRetryGeneration = loadGeneration
        AppLog.diagnostic("playback", level: .info, "gen=\(preRetryGeneration) item=\(playable.playableId.uuidString.prefix(8)) recovery_start")
        stalledResumeRecoveryTask = Task { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, self.loadGeneration == preRetryGeneration else {
                AppLog.diagnostic("playback", level: .info, "gen=\(preRetryGeneration) item=\(playable.playableId.uuidString.prefix(8)) recovery_cancelled_before_reload")
                return
            }
            let result = await self.loadPlayable(playable, recoveryReload: true)
            guard !Task.isCancelled else {
                AppLog.diagnostic("playback", level: .info, "gen=\(preRetryGeneration + 1) item=\(playable.playableId.uuidString.prefix(8)) recovery_cancelled")
                return
            }
            // If a newer load/navigation happened while we were reloading, don't
            // clobber it — loadPlayable's own generation guard already handles that
            // internally; this just avoids calling play() on top of it here.
            guard self.loadGeneration == preRetryGeneration + 1 else {
                AppLog.diagnostic("playback", level: .info, "gen=\(preRetryGeneration + 1) item=\(playable.playableId.uuidString.prefix(8)) recovery_cancelled_superseded")
                return
            }
            switch result {
            case .success:
                self.play()
                AppLog.diagnostic("playback", level: .info, "gen=\(preRetryGeneration + 1) item=\(playable.playableId.uuidString.prefix(8)) recovery_end result=success")
            case .failure(let error):
                #if DEBUG
                print("❌ Resume stall recovery failed to reload playable: \(error.localizedDescription)")
                #endif
                self.isPlaying = false
                AppLog.diagnostic("playback", level: .info, "gen=\(preRetryGeneration + 1) item=\(playable.playableId.uuidString.prefix(8)) recovery_end result=failure")
            }
        }
    }

    private func scheduleDeferredPostPlayWork() {
        let playbackStartTime = max(currentTime, 0.1)
        let now = Date()
        let audiobookObjectID = currentAudiobook?.objectID
        let episodeObjectID = (currentPlayable as? Episode)?.objectID
        let shouldAutoCacheEpisode = (currentPlayable as? Episode)?.playableFileURL == nil
        let currentPlayableId = currentPlayable?.playableId

        if let audiobookObjectID {
            Task(priority: .utility) {
                let progressTimestamp = now.timeIntervalSince1970
                let didSave = (try? await PersistenceController.shared.performBackgroundTask(name: "post-play-audiobook-history") { context in
                    guard let audiobook = try context.existingObject(with: audiobookObjectID) as? Audiobook else { return }
                    audiobook.lastPlayedDate = now
                    if audiobook.currentTime <= 0 {
                        audiobook.currentTime = playbackStartTime
                    }
                    if context.hasChanges {
                        try context.save()
                    }
                }) != nil

                if didSave {
                    await MainActor.run {
                        if let audiobookID = self.currentAudiobook?.id {
                            WatchConnectivityManager.recordAudiobookProgressTimestamp(for: audiobookID, at: progressTimestamp)
                        }
                        NotificationCenter.default.post(name: .playbackHistoryDidChange, object: nil)
                    }
                }
            }
        }

        if let episodeObjectID {
            Task(priority: .utility) {
                let progressTimestamp = now.timeIntervalSince1970
                let progressResult = try? await PersistenceController.shared.performBackgroundTask(name: "post-play-episode-history") { context in
                    guard let episode = try context.existingObject(with: episodeObjectID) as? Episode else { return false }

                    episode.playedDate = now
                    if episode.currentTime <= 0 {
                        episode.currentTime = playbackStartTime
                    }

                    // Playing a removed episode again brings it back to Continue Listening / On Deck.
                    let didClearSuppression = episode.isArchivedFromOnDeck
                    if didClearSuppression {
                        episode.isArchivedFromOnDeck = false
                    }

                    if context.hasChanges {
                        try context.save()
                    }

                    return didClearSuppression
                }

                let didSave = progressResult != nil

                if didSave {
                    await MainActor.run {
                        if let episodeID = (self.currentPlayable as? Episode)?.id {
                            WatchConnectivityManager.recordEpisodeProgressTimestamp(for: episodeID, at: progressTimestamp)
                        }
                        if progressResult == true {
                            SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackState)
                        }
                        NotificationCenter.default.post(name: .playbackHistoryDidChange, object: nil)
                    }
                }
            }
        }

        if currentAudiobook == nil, let playable = currentPlayable {
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self else { return }
                guard self.currentPlayable?.playableId == currentPlayableId else { return }

                self.updateNowPlayingForPlayable(playable)
                PerformanceLogger.shared.recordPodcastStartupStage("now_playing_metadata_updated", playableId: currentPlayableId)

                if shouldAutoCacheEpisode,
                   let episodeObjectID,
                   let episode = try? PersistenceController.shared.viewContext.existingObject(with: episodeObjectID) as? Episode {
                    Task { @MainActor [weak self] in
                        await PerformanceLogger.shared.waitForPodcastStartupJourneyToFinish()
                        guard let self else { return }
                        guard self.currentPlayable?.playableId == currentPlayableId else { return }
                        PodcastDownloadManager.shared.autoDownloadIfNeeded(episode)
                        PerformanceLogger.shared.recordPodcastStartupStage("episode_auto_cache_queued", playableId: currentPlayableId)
                    }
                }

                self.sendPlaybackStatusNudgeIfNeeded(for: currentPlayableId)
            }
        }
    }

    private func sendPlaybackStatusNudgeIfNeeded(for playableId: UUID?) {
        guard currentPlayable?.playableId == playableId else { return }
        guard WatchConnectivityManager.shared.canSendPlaybackUpdates,
              WatchConnectivityManager.shared.isWatchReachable else {
            return
        }

        let message: [String: Any] = [
            "action": "playbackStatusNudge",
            "sentAt": Date().timeIntervalSince1970
        ]
        WCSession.default.sendMessage(message, replyHandler: nil) { error in
            #if DEBUG
            print("📱❌ Nudge send failed: \(error.localizedDescription)")
            #endif
        }
    }

    func pause(interactionId: UUID? = nil, dueToSystemEvent: Bool = false) {
        playRequested = false
        AppLog.diagnostic("playback", level: .info, "gen=\(loadGeneration) item=\(currentPlayable?.playableId.uuidString.prefix(8) ?? "none") pause_requested")
        if !dueToSystemEvent {
            interruptionWasPlaying = false
            unexpectedPlayerPauseAt = nil
        }
        PerformanceLogger.shared.recordStage(interactionId, stageName: "audio_manager_pause_start")
        PerformanceLogger.shared.recordPodcastStartupStage("audio_manager_pause_start", playableId: currentPlayable?.playableId)
        pendingPlaybackInteractionId = nil
        stalledResumeRetried = false
        stalledResumeRecoveryTask?.cancel()
        stalledResumeRecoveryTask = nil

        player?.pause()
        PerformanceLogger.shared.recordStage(interactionId, stageName: "avplayer_pause_called")
        PerformanceLogger.shared.recordPodcastStartupStage("avplayer_pause_called", playableId: currentPlayable?.playableId)

        _ = markEpisodeAsPlayedIfThresholdMet(currentTime: currentTime, duration: duration)

        isPlaying = false
        PerformanceLogger.shared.recordStage(interactionId, stageName: "published_is_playing_updated")
        PerformanceLogger.shared.recordPodcastStartupStage("published_is_playing_false", playableId: currentPlayable?.playableId)

        if let book = currentAudiobook {
            Task { @MainActor in
                book.currentTime = currentTime
                PersistenceController.shared.save()
                if let bookID = book.id {
                    WatchConnectivityManager.recordAudiobookProgressTimestamp(for: bookID)
                }
                PlaybackRestorationCoordinator.shared.persist(playable: book, position: self.currentTime)
                NotificationCenter.default.post(name: .playbackPositionDidPersist, object: nil)
            }
        } else if let episode = currentPlayable as? Episode, let episodeID = episode.id {
            // Persist to Core Data (not just the restoration coordinator) so the resume
            // position survives a later stop()/reload even if the periodic 5s save hasn't
            // fired yet — mirrors the audiobook branch above.
            episode.currentTime = currentTime
            PersistenceController.shared.save()
            WatchConnectivityManager.recordEpisodeProgressTimestamp(for: episodeID)
            PlaybackRestorationCoordinator.shared.persist(playable: episode, position: currentTime)
            NotificationCenter.default.post(name: .playbackPositionDidPersist, object: nil)
        }

        // Update Now Playing info for podcast episodes (rate=0 when paused)
        if currentAudiobook == nil, let playable = currentPlayable {
            updateNowPlayingForPlayable(playable)
        }

        throttledNotifyStateChange(force: true)

        if !dueToSystemEvent {
            pauseTimestamp = Date()
        }

        PerformanceLogger.shared.endPodcastStartupJourneyIfPauseWasRequested(for: currentPlayable?.playableId)
        PerformanceLogger.shared.endInteraction(interactionId)
    }

    private func markAudioStartedIfNeeded() {
        guard currentTime > playbackStartBaselineTime + 0.05 else { return }
        guard let interactionId = pendingPlaybackInteractionId else { return }
        PerformanceLogger.shared.recordStage(interactionId, stageName: "audio_output_started")
        PerformanceLogger.shared.recordPodcastStartupStage("audio_output_started", playableId: currentPlayable?.playableId)
        PerformanceLogger.shared.endInteraction(interactionId)
        pendingPlaybackInteractionId = nil
    }

    func stop() {
        playRequested = false
        stalledResumeRetried = false
        stalledResumeRecoveryTask?.cancel()
        stalledResumeRecoveryTask = nil
        interruptionWasPlaying = false
        unexpectedPlayerPauseAt = nil
        PerformanceLogger.shared.endPodcastStartupJourney(
            for: currentPlayable?.playableId,
            finalStage: "playback_stopped"
        )
        if sleepTimerActive || sleepTimerArmed {
            stopSleepTimer()
        }
        nowPlayingArtworkTask?.cancel()
        player?.pause()
        player?.seek(to: .zero)
        isPlaying = false
        isBuffering = false
        pauseTimestamp = nil
        // Reset monotonic guard so next session doesn't reject valid position 0
        lastMonotonicTime = 0
        seekGraceUntil = nil
        let markedComplete = markEpisodeAsPlayedIfThresholdMet(currentTime: currentTime, duration: duration)
        // Capture the real position before zeroing, so we don't persist position 0
        // to the restoration coordinator (which would make recovery from bugs harder).
        let preStopPosition = currentTime
        _currentTime = 0
        // Swiping the mini player away tears down the player and forces a full reload on
        // the next tap, which re-derives the resume position from the episode's Core Data
        // record. The periodic 5s throttled save may not have fired (or may be stale), so
        // persist the last position to Core Data here — mirroring the audiobook pause path.
        // Skip when the episode was just marked complete (it already zeroed currentTime).
        if !markedComplete, let currentPlayable, preStopPosition > 0 {
            if let book = currentPlayable as? Audiobook {
                book.currentTime = preStopPosition
                PersistenceController.shared.save()
            } else if let episode = currentPlayable as? Episode {
                episode.currentTime = preStopPosition
                PersistenceController.shared.save()
            }
            PlaybackRestorationCoordinator.shared.persist(playable: currentPlayable, position: preStopPosition)
            NotificationCenter.default.post(name: .playbackPositionDidPersist, object: nil)
        }
        throttledNotifyStateChange(force: true)
    }

    func seek(to time: TimeInterval, interactionId: UUID? = nil) {
        // Manual seek cancels any pending resume-rewind
        pauseTimestamp = nil
        // A seek the listener asked for (not an automatic ad skip) is theirs to keep, ad or not.
        if !adSkipSeekInProgress { adSkip.userSeek(to: time) }
        PerformanceLogger.shared.recordStage(interactionId, stageName: "audio_manager_seek_start")
        #if DEBUG
        print("🎯 AudioManager seeking to: \(time) seconds")
        #endif

        if let audiobook = currentAudiobook, !audiobook.sortedSourceParts.isEmpty {
            seekMultipartAudiobook(audiobook, to: time, interactionId: interactionId)
            return
        }

        let cm = CMTime(seconds: time, preferredTimescale: 600)
        PerformanceLogger.shared.recordStage(interactionId, stageName: "seek_prepared")

        player?.seek(to: cm) { [weak self] completed in
            PerformanceLogger.shared.recordStage(interactionId, stageName: "seek_completed")
            Task { @MainActor [weak self] in
                guard let self else { return }
                if completed {
                    #if DEBUG
                    print("✅ Seek completed successfully to: \(time) seconds")
                    #endif
                    self.currentTime = time
                    self.lastMonotonicTime = time
                    self.seekGraceUntil = Date().addingTimeInterval(2.0)
                    if let bookID = self.currentAudiobook?.id {
                        WatchConnectivityManager.recordAudiobookProgressTimestamp(for: bookID)
                    } else if let episodeID = (self.currentPlayable as? Episode)?.id {
                        WatchConnectivityManager.recordEpisodeProgressTimestamp(for: episodeID)
                    }
                    if let playable = self.currentPlayable {
                        PlaybackRestorationCoordinator.shared.persist(playable: playable, position: time)
                    }
                    if self.currentAudiobook == nil, let playable = self.currentPlayable {
                        self.updateNowPlayingForPlayable(playable)
                    }
                    self.throttledNotifyStateChange(force: true)
                    PerformanceLogger.shared.recordStage(interactionId, stageName: "state_updated")

        WatchConnectivityManager.shared.syncSeekOperation(to: time)

                    PerformanceLogger.shared.endInteraction(interactionId)
                } else {
                    #if DEBUG
                    print("❌ Seek failed to: \(time) seconds")
                    #endif
                    PerformanceLogger.shared.endInteraction(interactionId)
                }
            }
        }
    }

    // MARK: Ad skipping (PP-2)

    /// Re-reads the usable ad ranges for the loaded episode (after loading, or when marks or
    /// the show's switch change). Episodes only; no ranges means no behaviour change.
    func refreshAdSkipRanges() {
        var ranges: [AdRange] = []
        if currentAudiobook == nil, let episode = currentPlayable as? Episode, let provider = adSkipRangesProvider {
            ranges = provider(episode, duration)
        }
        adSkip.configure(ranges: ranges, duration: duration)
        if adSkipRanges != ranges { adSkipRanges = ranges }
        if ranges.isEmpty, adSkipEvent != nil { dismissAdSkipEvent() }
    }

    private func clearAdSkip() {
        adSkip.reset()
        if !adSkipRanges.isEmpty { adSkipRanges = [] }
        dismissAdSkipEvent()
    }

    /// Called from the existing periodic time observer, only while ranges exist.
    private func handleAdSkipTick(_ time: TimeInterval) {
        guard isPlaying, currentAudiobook == nil,
              case let .skip(range, target)? = adSkip.tick(time: time) else { return }
        // Goes through the normal seek path (Now Playing, restoration, Watch echo); flagged so
        // it is not mistaken for the listener's own seek.
        adSkipSeekInProgress = true
        seek(to: target)
        adSkipSeekInProgress = false

        let event = AdSkipEvent(range: range, skippedFrom: time, skippedTo: target)
        adSkipEvent = event
        adSkipEventClearTask?.cancel()
        adSkipEventClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, self?.adSkipEvent?.id == event.id else { return }
            self?.adSkipEvent = nil
        }
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: "Ad skipped")
        }
    }

    /// "Undo" on the banner: back to the start of the ad, which then plays.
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

    private func seekMultipartAudiobook(_ audiobook: Audiobook, to time: TimeInterval, interactionId: UUID?) {
        let sourceParts = audiobook.sortedSourceParts
        guard let targetContext = sourcePartContext(for: audiobook, sourceParts: sourceParts, targetTime: time) else {
            #if DEBUG
            print("❌ Multipart seek failed: no source part for \(time)s")
            #endif
            return
        }

        let wasPlaying = isPlaying
        let currentIndex = currentSourcePartIndex
        audiobook.currentTime = time
        currentTime = time

        if currentIndex == targetContext.index {
            let cm = CMTime(seconds: targetContext.localOffset, preferredTimescale: 600)
            player?.seek(to: cm) { [weak self] completed in
                PerformanceLogger.shared.recordStage(interactionId, stageName: "seek_completed")
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if completed {
                        self.lastMonotonicTime = time
                        self.seekGraceUntil = Date().addingTimeInterval(2.0)
                        if let bookID = self.currentAudiobook?.id {
                            WatchConnectivityManager.recordAudiobookProgressTimestamp(for: bookID)
                        }
                        PlaybackRestorationCoordinator.shared.persist(playable: audiobook, position: time)
                        self.throttledNotifyStateChange(force: true)
                        WatchConnectivityManager.shared.syncSeekOperation(to: time)
                    }
                }
            }
            return
        }

        loadGeneration &+= 1
        let generation = loadGeneration
        seekGraceUntil = Date().addingTimeInterval(3.0)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.loadMultipartAudiobook(
                audiobook,
                sourceParts: sourceParts,
                targetTime: time,
                capturedGeneration: generation,
                autoPlayAfterLoad: wasPlaying
            )
            if case .success = result {
                self.lastMonotonicTime = time
                WatchConnectivityManager.recordAudiobookProgressTimestamp(for: audiobook.playableId)
                PlaybackRestorationCoordinator.shared.persist(playable: audiobook, position: time)
                self.throttledNotifyStateChange(force: true)
                WatchConnectivityManager.shared.syncSeekOperation(to: time)
            }
        }
    }

    /// Moves a loaded, paused player to a position another device (the Watch) reported, so
    /// the next play() resumes there. Unlike seek(), it does not echo a seek back to the Watch
    /// or re-stamp progress as new phone activity. Does nothing while playing.
    func movePausedPlayer(to time: TimeInterval) {
        guard !isPlaying, time.isFinite, time >= 0 else { return }
        currentTime = time
        guard player != nil else { return }
        lastMonotonicTime = time
        seekGraceUntil = Date().addingTimeInterval(2.0)

        if let audiobook = currentAudiobook, !audiobook.sortedSourceParts.isEmpty {
            let sourceParts = audiobook.sortedSourceParts
            guard let target = sourcePartContext(for: audiobook, sourceParts: sourceParts, targetTime: time) else { return }
            if target.index != currentSourcePartIndex {
                loadGeneration &+= 1
                let generation = loadGeneration
                Task { @MainActor [weak self] in
                    _ = await self?.loadMultipartAudiobook(
                        audiobook, sourceParts: sourceParts, targetTime: time,
                        capturedGeneration: generation, autoPlayAfterLoad: false
                    )
                }
                return
            }
            player?.seek(to: CMTime(seconds: target.localOffset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            return
        }
        player?.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    var skipForwardInterval: TimeInterval {
        if let playable = currentPlayable {
            return playable.playableType.skipForwardInterval
        }
        return AppPreferences.skipForwardInterval()
    }

    var skipBackwardInterval: TimeInterval {
        if let playable = currentPlayable {
            return playable.playableType.skipBackwardInterval
        }
        return AppPreferences.skipBackwardInterval()
    }

    /// Authoritative playback position from AVPlayer, bypassing the `currentTime`
    /// property which can be transiently stale due to Watch sync overwrites.
    private var authoritativePlaybackPosition: TimeInterval {
        if let playerTime = player?.currentTime(), playerTime.isValid && !playerTime.isIndefinite {
            let seconds = CMTimeGetSeconds(playerTime)
            if seconds >= 0 { return seconds + currentSourcePartStartTime }
        }
        return currentTime
    }

    func skipForward(seconds: TimeInterval? = nil, interactionId: UUID? = nil) {
        PerformanceLogger.shared.recordStage(interactionId, stageName: "audio_manager_skip_forward")
        let interval = seconds ?? skipForwardInterval
        let baseTime = authoritativePlaybackPosition
        let newTime = min(baseTime + interval, duration)
        PerformanceLogger.shared.recordStage(interactionId, stageName: "calculated_new_time")
        seek(to: newTime, interactionId: interactionId)
    }

    func skipBackward(seconds: TimeInterval? = nil, interactionId: UUID? = nil) {
        PerformanceLogger.shared.recordStage(interactionId, stageName: "audio_manager_skip_backward")
        let interval = seconds ?? skipBackwardInterval
        let baseTime = authoritativePlaybackPosition
        let newTime = max(baseTime - interval, 0)
        PerformanceLogger.shared.recordStage(interactionId, stageName: "calculated_new_time")
        seek(to: newTime, interactionId: interactionId)
    }

    // MARK: - Resume Rewind

    /// Called from play() to rewind if the user paused for longer than the threshold.
    /// Only acts on user-initiated pauses (pauseTimestamp is not set by interruption handlers).
    private func applyResumeRewindIfNeeded() {
        guard AppPreferences.resumeRewindEnabled(),
              let pauseTime = pauseTimestamp else {
            pauseTimestamp = nil
            return
        }

        let pauseDuration = Date().timeIntervalSince(pauseTime)
        let threshold = AppPreferences.resumeRewindThreshold()
        let amount = AppPreferences.resumeRewindAmount()

        if pauseDuration >= threshold {
            let target = max(0, currentTime - amount)
            #if DEBUG
            print("⏮️ Resume rewind: paused \(Int(pauseDuration))s — rewinding \(Int(amount))s to \(Int(target))s")
            #endif
            // A resume-rewind moves currentTime *backward*, which the stalled-resume
            // detector would otherwise read as "playback never advanced after play()"
            // and wrongly rebuild the player (audio plays ~3s, then pauses). Set the
            // seek grace so recoverFromStalledResumeIfNeeded skips this resume, exactly
            // as its own comment anticipates for seeks during the wait window. Cover the
            // full 2s recovery wait plus a margin.
            seekGraceUntil = Date().addingTimeInterval(3.0)
            // Seek directly without clearing pauseTimestamp (seek() would clear it, but we're
            // already inside play() so the rewind is the final action before playback starts)
            let cm = CMTime(seconds: target, preferredTimescale: 600)
            player?.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        }

        pauseTimestamp = nil
    }

    func setPlaybackRate(_ rate: Float) {
        let clampedRate = min(max(rate, 0.5), 2.0)
        playbackRate = clampedRate
        player?.defaultRate = clampedRate
        if isPlaying {
            player?.rate = clampedRate
        }
        persistPlaybackRate(clampedRate, for: currentPlayable)
        throttledNotifyStateChange(force: true)
    }

    /// Speed is remembered per audiobook and per podcast show (all episodes of a show share it).
    static func storedPlaybackRate(for playable: Playable?) -> Float {
        let stored: Double?
        switch playable {
        case let audiobook as Audiobook: stored = audiobook.customSpeed
        case let episode as Episode: stored = episode.podcast?.customSpeed
        default: stored = nil
        }
        guard let stored, stored.isFinite, stored > 0 else { return 1.0 }
        return min(max(Float(stored), 0.5), 2.0)
    }

    private func persistPlaybackRate(_ rate: Float, for playable: Playable?) {
        switch playable {
        case let audiobook as Audiobook:
            guard Float(audiobook.customSpeed) != rate else { return }
            audiobook.customSpeed = Double(rate)
        case let episode as Episode:
            guard let podcast = episode.podcast, Float(podcast.customSpeed) != rate else { return }
            podcast.customSpeed = Double(rate)
        default:
            return
        }
        PersistenceController.shared.save()
        PlaybackSpeedSync.recordLocalChange(for: playable)
    }

    /// Re-read the current item's speed after it was changed elsewhere (the Watch).
    func reloadPlaybackRateFromStore() {
        guard let currentPlayable else { return }
        applyStoredPlaybackRate(for: currentPlayable)
        throttledNotifyStateChange(force: true)
    }

    /// Adopt the newly loaded item's remembered speed. play() starts at defaultRate, so keep both in step.
    private func applyStoredPlaybackRate(for playable: Playable) {
        let rate = Self.storedPlaybackRate(for: playable)
        if playbackRate != rate { playbackRate = rate }
        player?.defaultRate = rate
        if isPlaying { player?.rate = rate }
    }

    func setVolume(_ newVolume: Double) {
        let clamped = max(0.0, min(1.0, newVolume))
        lastVolumeChangeTime = Date()
        volume = clamped
        player?.volume = Float(clamped)
        UserDefaults.standard.set(clamped, forKey: "phone_player_volume")
        
        if sleepTimerActive {
            if isFadingOut {
                cancelSleepFadeOutAndCaptureCurrentVolume()
                #if DEBUG
                print("🔊 Manual volume adjustment during fade-out - cancelling fade (new volume: \(String(format: "%.2f", clamped)))")
                #endif
            } else {
                sleepTimerVolumeSnapshot = captureSleepTimerVolumeSnapshot()
            }
        } else {
            #if DEBUG
            print("📱 Volume set to: \(String(format: "%.2f", clamped))")
            #endif
        }
        
        throttledNotifyStateChange()
    }
    
    func startSleepTimer(minutes: Int) {
        startSleepTimer(duration: TimeInterval(minutes * 60), lastMinutes: minutes)
    }

    func restoreSleepTimer(remaining: TimeInterval) {
        guard remaining > 0 else { return }
        startSleepTimer(duration: remaining, lastMinutes: max(1, Int(ceil(remaining / 60))))
    }

    private func startSleepTimer(duration: TimeInterval, lastMinutes: Int) {
        stopSleepTimer()
        sleepTimerRemaining = duration
        sleepTimerActive = true
        lastSleepTimerMinutes = lastMinutes
        sleepTimerArmed = true
        sleepTimerArmedPlayableId = currentPlayable?.playableId
        sleepTimerVolumeSnapshot = captureSleepTimerVolumeSnapshot()
        isFadingOut = false
        sleepFadeStartDate = nil

        sleepTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.sleepTimerRemaining -= 1
            
            if self.sleepTimerRemaining <= 0 {
                self.handleSleepTimerExpiration()
            } else if self.sleepTimerRemaining <= self.fadeOutDuration && !self.isFadingOut {
                self.beginSleepFadeOut()
            }
            
            self.throttledNotifyStateChange()
        }
        throttledNotifyStateChange(force: true)
        #if DEBUG
        print("⏰ Sleep timer started for \(Int(duration)) seconds")
        #endif
    }

    func stopSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        stopSleepFadeTimer()
        sleepTimerActive = false
        sleepTimerRemaining = 0
        sleepTimerArmed = false
        sleepTimerArmedPlayableId = nil
        lastSleepTimerMinutes = 0
        
        if isFadingOut {
            restoreVolumeAfterFadeOut()
        }

        isFadingOut = false
        sleepFadeStartDate = nil
        sleepTimerVolumeSnapshot = nil
        throttledNotifyStateChange(force: true)
        #if DEBUG
        print("⏰ Sleep timer stopped")
        #endif
    }

    func getSleepTimerOptions() -> [Int] {
        return [5, 10, 15, 30, 60, 120]
    }
    
    // MARK: - Volume Fade-Out Methods
    
    private func beginSleepFadeOut() {
        guard sleepTimerActive, !isFadingOut else { return }

        isFadingOut = true
        sleepFadeStartDate = Date()
        startSleepFadeTimer()
        updateFadeOutVolume()
        #if DEBUG
        print("🔉 Sleep timer fade-out started (\(Int(sleepTimerRemaining))s remaining)")
        #endif
    }
    
    private func updateFadeOutVolume() {
        guard isFadingOut, let snapshot = sleepTimerVolumeSnapshot else { return }
        guard let sleepFadeStartDate else { return }
        
        let elapsed = Date().timeIntervalSince(sleepFadeStartDate)
        let fadeProgress = elapsed / fadeOutDuration
        let fadeProgressClamped = max(0.0, min(1.0, fadeProgress))
        
        let easedProgress = 1.0 - pow(1.0 - fadeProgressClamped, 2.0)
        
        let targetVolume = snapshot.effectiveVolume * (1.0 - easedProgress)
        let minVolume: Double = 0.05 // Don't go completely silent until the very end
        let newVolume = max(minVolume * snapshot.effectiveVolume, targetVolume)
        let newPlayerVolume = SleepTimerMath.scaledPlayerVolume(
            originalEffectiveVolume: snapshot.effectiveVolume,
            originalPlayerVolume: snapshot.playerVolume,
            currentEffectiveVolume: newVolume
        )
        
        volume = newVolume
        player?.volume = newPlayerVolume
        
        #if DEBUG
        print("🔉 Sleep fade: \(String(format: "%.2f", fadeProgressClamped)) -> volume: \(String(format: "%.2f", newVolume))")
        #endif
    }
    
    private func restoreVolumeAfterFadeOut() {
        guard let snapshot = sleepTimerVolumeSnapshot else { return }
        volume = snapshot.effectiveVolume
        player?.volume = 1.0
        UserDefaults.standard.set(snapshot.effectiveVolume, forKey: "phone_player_volume")
        #if DEBUG
        print("🔊 Volume restored to: \(String(format: "%.2f", snapshot.effectiveVolume)), player.volume = 1.0")
        #endif
    }

    private func captureSleepTimerVolumeSnapshot() -> SleepTimerVolumeSnapshot {
        let effectiveVolume = max(0.0, min(1.0, volume))
        let playerVolume = player?.volume ?? Float(effectiveVolume)
        return SleepTimerVolumeSnapshot(
            effectiveVolume: effectiveVolume,
            playerVolume: playerVolume
        )
    }

    private func cancelSleepFadeOutAndCaptureCurrentVolume() {
        isFadingOut = false
        stopSleepFadeTimer()
        sleepFadeStartDate = nil
        sleepTimerVolumeSnapshot = captureSleepTimerVolumeSnapshot()
    }

    private func startSleepFadeTimer() {
        stopSleepFadeTimer()
        sleepFadeTimer = Timer.scheduledTimer(withTimeInterval: sleepTimerFadeTickInterval, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard self.sleepTimerActive, self.isFadingOut else {
                self.stopSleepFadeTimer()
                return
            }

            self.updateFadeOutVolume()
        }
    }

    private func stopSleepFadeTimer() {
        sleepFadeTimer?.invalidate()
        sleepFadeTimer = nil
    }

    private func handleSleepTimerExpiration() {
        interruptionWasPlaying = false
        unexpectedPlayerPauseAt = nil
        sleepTimer?.invalidate()
        sleepTimer = nil
        stopSleepFadeTimer()
        sleepTimerActive = false
        sleepTimerRemaining = 0
        isFadingOut = false
        sleepFadeStartDate = nil

        player?.pause()
        isPlaying = false

        if currentAudiobook == nil, let playable = currentPlayable {
            updateNowPlayingForPlayable(playable)
        }

        pauseTimestamp = nil

        let rewindTarget = SleepTimerMath.rewindTarget(
            currentTime: currentTime,
            rewindWindow: sleepTimerExpiryRewindWindow
        )

        seek(to: rewindTarget)
        restoreVolumeAfterFadeOut()
        sleepTimerVolumeSnapshot = nil

        throttledNotifyStateChange(force: true)
        #if DEBUG
        print("💤 Sleep timer expired - paused playback and rewound to \(Int(rewindTarget))s")
        #endif
    }

    private func clearSleepTimerSessionForPlayableTransition(to newPlayableId: UUID?) {
        guard currentPlayable?.playableId != newPlayableId else { return }
        guard sleepTimerActive || sleepTimerArmed else { return }

        stopSleepTimer()
    }
    
    private func throttledNotifyStateChange(force: Bool = false) {
        let now = CACurrentMediaTime()
        if !force && (now - lastStateNotifyAt) < stateNotifyMinInterval {
            return
        }
        lastStateNotifyAt = now
        notifyStateChange(force: force)
    }

    private func notifyStateChange(force: Bool = false) {
        // EVENT-DRIVEN: Only notify when meaningful state actually changes
        var hasStateChange = false
        var changeDescription = ""

        // Check for meaningful state changes
        if lastNotifiedIsPlaying != isPlaying {
            hasStateChange = true
            changeDescription += "playing "
            lastNotifiedIsPlaying = isPlaying
        }

        if lastNotifiedPlaybackRate != playbackRate {
            hasStateChange = true
            changeDescription += "rate "
            lastNotifiedPlaybackRate = playbackRate
        }

        if lastNotifiedSleepTimerActive != sleepTimerActive {
            hasStateChange = true
            changeDescription += "sleep "
            lastNotifiedSleepTimerActive = sleepTimerActive
        }

        // Only send notification if there's an actual state change
        if force || hasStateChange {
            #if DEBUG
            print("📡 EVENT-DRIVEN: Notifying state change: \(changeDescription.trimmingCharacters(in: .whitespaces))")
            #endif
            var state: [String: Any] = [
                "isPlaying": isPlaying,
                "currentTime": currentTime,
                "duration": duration,
                "progress": duration > 0 ? currentTime / duration : 0,
                "playbackRate": playbackRate,
                "sleepTimerActive": sleepTimerActive,
                "sleepTimerRemaining": sleepTimerRemaining
            ]
            NotificationCenter.default.post(name: .audioPlayerStateChanged, object: nil, userInfo: state)
        }
    }

    @objc nonisolated private func itemDidFinish(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if await self.advanceToNextSourcePartIfNeeded() {
                return
            }
            let finishedPlayable = self.currentPlayable
            self.handleNaturalPlaybackCompletion(finishedPlayable: finishedPlayable)
        }
    }

    private func advanceToNextSourcePartIfNeeded() async -> Bool {
        guard let audiobook = currentAudiobook,
              !currentSourceParts.isEmpty,
              let currentSourcePartIndex else {
            return false
        }

        let nextIndex = currentSourcePartIndex + 1
        guard currentSourceParts.indices.contains(nextIndex) else {
            return false
        }

        let nextPart = currentSourceParts[nextIndex]
        audiobook.currentTime = nextPart.startTime
        currentTime = nextPart.startTime

        loadGeneration &+= 1
        let generation = loadGeneration
        let result = await loadMultipartAudiobook(
            audiobook,
            sourceParts: currentSourceParts,
            targetTime: nextPart.startTime,
            capturedGeneration: generation,
            autoPlayAfterLoad: true
        )

        if case .failure(let error) = result {
            #if DEBUG
            print("❌ Failed to advance multipart audiobook to next source part: \(error.localizedDescription)")
            #endif
            return false
        }
        return true
    }

    @discardableResult
    func handleNaturalPlaybackCompletion(finishedPlayable: Playable?) -> [String: Any]? {
        let sleepTimerRemainingAtCompletion = sleepTimerActive ? sleepTimerRemaining : 0
        stop()

        guard let finishedPlayable else {
            return nil
        }

        let now = Date()

        if let audiobook = finishedPlayable as? Audiobook {
            audiobook.isCompleted = true
            audiobook.currentTime = 0
            audiobook.lastPlayedDate = now
        } else if let episode = finishedPlayable as? Episode {
                episode.isPlayed = true
            episode.isNew = false
            episode.playedDate = now
            episode.currentTime = 0
        }

        PersistenceController.shared.save()
        if let audiobook = finishedPlayable as? Audiobook, let audiobookID = audiobook.id {
            WatchConnectivityManager.recordAudiobookProgressTimestamp(for: audiobookID, at: now.timeIntervalSince1970)
        } else if let episode = finishedPlayable as? Episode, let episodeID = episode.id {
            WatchConnectivityManager.recordEpisodeProgressTimestamp(for: episodeID, at: now.timeIntervalSince1970)
            Task { @MainActor in
                PodcastDownloadManager.shared.handleEpisodesMarkedPlayed([episode])
                SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackCompleted)
            }
        }
        NotificationCenter.default.post(name: .playbackHistoryDidChange, object: nil)

        let completionInfo: [String: Any] = [
            PlaybackCompletionUserInfoKey.playableId: finishedPlayable.playableId,
            PlaybackCompletionUserInfoKey.playableType: serializedPlayableType(finishedPlayable.playableType),
            PlaybackCompletionUserInfoKey.sleepTimerRemaining: sleepTimerRemainingAtCompletion
        ]
        NotificationCenter.default.post(name: .playbackItemDidFinishNaturally, object: nil, userInfo: completionInfo)
        throttledNotifyStateChange(force: true)
        return completionInfo
    }

    private func serializedPlayableType(_ type: PlayableType) -> String {
        switch type {
        case .audiobook:
            return "audiobook"
        case .podcastEpisode:
            return "podcastEpisode"
        }
    }
    
    @objc nonisolated private func playerItemFailed(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            #if DEBUG
            print("❌ PlayerItem failed to play to end: \(notification)")
            #endif
            if let item = notification.object as? AVPlayerItem,
               let error = item.error {
                #if DEBUG
                print("❌ PlayerItem error details: \(error.localizedDescription)")
                #endif
                #if DEBUG
                print("❌ PlayerItem error code: \((error as NSError).code)")
                #endif
            }
            self.pause()
            self.throttledNotifyStateChange(force: true)
        }
    }
    
    deinit {
        #if DEBUG
        print("🧹 AudioManager deinit - cleaning up resources")
        #endif
        MainActor.assumeIsolated {
            cleanupResources()
        }
    }
    
    private func cleanupResources() {
        interruptionWasPlaying = false
        unexpectedPlayerPauseAt = nil
        timeControlStatusObservation?.invalidate()
        timeControlStatusObservation = nil
        #if DEBUG
        print("🧹 Starting AudioManager resource cleanup...")
        #endif
        if isPlaying {
            player?.pause()
            isPlaying = false
            #if DEBUG
            print("⏸️ Stopped playback during cleanup")
            #endif
        }
        if let securityURL = currentSecurityScopedURL {
            securityURL.stopAccessingSecurityScopedResource()
            currentSecurityScopedURL = nil
            #if DEBUG
            print("🔒 Stopped accessing security-scoped resource")
            #endif
        }
        // Remove time observer - always cleanup if observer exists, regardless of player state
        if let obs = timeObserver {
            player?.removeTimeObserver(obs)
            timeObserver = nil
            #if DEBUG
            print("⏰ Removed time observer")
            #endif
        }
        
        // Clean up volume observer
        volumeObserver?.invalidate()
        volumeObserver = nil
        #if DEBUG
        print("🔊 Volume observer cleaned up")
        #endif
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #if DEBUG
            print("✅ Audio session deactivated")
            #endif
        } catch {
            #if DEBUG
            print("❌ Failed to deactivate audio session: \(error.localizedDescription)")
            #endif
        }
        MediaPlayerManager.shared.clearNowPlayingInfo()
        #if DEBUG
        print("📱 Cleared lock screen metadata")
        #endif
        if let playerItem = playerItem {
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemDidPlayToEndTime, object: playerItem)
            NotificationCenter.default.removeObserver(self, name: .AVPlayerItemFailedToPlayToEndTime, object: playerItem)
            #if DEBUG
            print("🎬 Removed PlayerItem observers")
            #endif
        }
        player?.replaceCurrentItem(with: nil)
        playerItem = nil
        player = nil
        #if DEBUG
        print("🎵 Released player resources")
        #endif
        if sleepTimerActive || sleepTimerArmed {
            stopSleepTimer()
            #if DEBUG
            print("⏰ Stopped sleep timer")
            #endif
        }
        NotificationCenter.default.removeObserver(self)
        #if DEBUG
        print("📢 Removed notification observers")
        #endif
        cancellables.removeAll()
        #if DEBUG
        print("🔗 Cancelled Combine subscriptions")
        #endif
        clearPlaybackSections()
        currentAudiobook = nil
        clearAdSkip()
        currentPlayable = nil
        isBuffering = false
        _currentTime = 0
        _duration = 0
        playbackRate = 1.0
        #if DEBUG
        print("🔄 Reset state variables")
        #endif
        #if DEBUG
        print("✅ AudioManager resource cleanup completed successfully")
        #endif
    }
    
}

extension AudioManager {
    struct ChapterInfo {
        let title: String?
        let time: TimeInterval
    }

    func preparePlayablePlaybackForTesting(from url: URL, playable: Playable) -> Result<Void, AudioError> {
        preparePlayablePlayback(from: url, playable: playable)
    }

    func setupAudiobookPlayerForTesting(audiobook: Audiobook, duration: TimeInterval, startFromBeginning: Bool = false) {
        let url = audiobook.fileURL ?? URL(string: "https://example.com/\(UUID().uuidString).mp3")!
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        setupPlayer(
            with: item,
            duration: CMTime(seconds: duration, preferredTimescale: 600),
            audiobook: audiobook,
            restorePositionOverride: startFromBeginning ? 0 : nil
        )
    }

    var playerVolumeForTesting: Float? {
        player?.volume
    }

    var playerPositionForTesting: TimeInterval? {
        guard let time = player?.currentTime(), time.isValid, !time.isIndefinite else { return nil }
        return CMTimeGetSeconds(time) + currentSourcePartStartTime
    }

    var playerItemIsReadyForTesting: Bool {
        playerItem?.status == .readyToPlay
    }

    struct SourcePartPlaybackContextSummaryForTesting: Equatable {
        let partIndex: Int
        let partStartTime: TimeInterval
        let localOffset: TimeInterval
    }

    func sourcePartPlaybackContextForTesting(
        audiobook: Audiobook,
        targetTime: TimeInterval
    ) -> SourcePartPlaybackContextSummaryForTesting? {
        let sourceParts = audiobook.sortedSourceParts
        guard let context = sourcePartContext(for: audiobook, sourceParts: sourceParts, targetTime: targetTime) else {
            return nil
        }
        return SourcePartPlaybackContextSummaryForTesting(
            partIndex: context.index,
            partStartTime: context.part.startTime,
            localOffset: context.localOffset
        )
    }

    func nextSourcePartStartTimeForTesting(audiobook: Audiobook, afterPartIndex partIndex: Int) -> TimeInterval? {
        let sourceParts = audiobook.sortedSourceParts
        let nextIndex = partIndex + 1
        guard sourceParts.indices.contains(nextIndex) else { return nil }
        return sourceParts[nextIndex].startTime
    }

    func resetForTesting() {
        cleanupResources()
        setupAudioSession()
        setupMediaPlayerIntegration()
        syncEffectiveVolumeFromPreferences()
    }
    
    /// Comprehensive metadata analysis for debugging chapter detection issues
    nonisolated func analyzeFileMetadata(for url: URL) async -> String {
        #if DEBUG
        print("🔬 METADATA ANALYSIS: Starting comprehensive analysis of \(url.lastPathComponent)")
        #endif
        let asset = AVURLAsset(url: url)
        var report = "METADATA ANALYSIS REPORT\n"
        report += "========================\n"
        report += "File: \(url.lastPathComponent)\n\n"
        
        // Basic asset information
        let duration = (try? await asset.load(.duration)) ?? .zero
        let durationSeconds = CMTimeGetSeconds(duration)
        report += "Duration: \(String(format: "%.2f", durationSeconds)) seconds\n"
        
        let allTracks = (try? await asset.load(.tracks)) ?? []
        report += "Total tracks: \(allTracks.count)\n"
        
        for (index, track) in allTracks.enumerated() {
            report += "  Track \(index + 1): \(track.mediaType.rawValue)\n"
        }
        
        report += "\n--- METADATA ANALYSIS ---\n"
        
        // Check chapter metadata groups
        let preferred = Locale.preferredLanguages
        let langs = preferred.isEmpty ? ["en"] : preferred
        let chapterGroups = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: langs)) ?? []
        report += "Chapter metadata groups: \(chapterGroups.count)\n"
        
        for (index, group) in chapterGroups.enumerated() {
            let start = CMTimeGetSeconds(group.timeRange.start)
            let duration = CMTimeGetSeconds(group.timeRange.duration)
            report += "  Group \(index + 1): Start=\(String(format: "%.2f", start))s, Duration=\(String(format: "%.2f", duration))s\n"
            report += "    Items: \(group.items.count)\n"
            
            for (itemIndex, item) in group.items.enumerated() {
                report += "      Item \(itemIndex + 1):\n"
                if let key = item.commonKey {
                    report += "        Common key: \(key.rawValue)\n"
                }
                if let identifier = item.identifier {
                    report += "        Identifier: \(identifier.rawValue)\n"
                }
                if let keySpace = item.keySpace {
                    report += "        Key space: \(keySpace.rawValue)\n"
                }
                if let stringValue = try? await item.load(.stringValue) {
                    report += "        String value: '\(stringValue)'\n"
                }
                if let dataValue = try? await item.load(.dataValue) {
                    report += "        Data value: \(dataValue.count) bytes\n"
                }
            }
        }
        
        // Analyze all metadata
        let allMetadata = (try? await asset.load(.metadata)) ?? []
        report += "\n--- ALL METADATA ITEMS (\(allMetadata.count)) ---\n"
        
        for (index, item) in allMetadata.enumerated() {
            report += "Metadata item \(index + 1):\n"
            if let keySpace = item.keySpace {
                report += "  Key space: \(keySpace.rawValue)\n"
            }
            if let key = item.commonKey {
                report += "  Common key: \(key.rawValue)\n"
            }
            if let identifier = item.identifier {
                report += "  Identifier: \(identifier.rawValue)\n"
            }
            if let stringValue = try? await item.load(.stringValue) {
                report += "  String value: '\(stringValue)'\n"
            }
            if let dataValue = try? await item.load(.dataValue) {
                report += "  Data value: \(dataValue.count) bytes\n"
            }
            report += "\n"
        }
        
        // Analyze metadata tracks
        let metadataTracks = (try? await asset.loadTracks(withMediaType: .metadata)) ?? []
        report += "\n--- METADATA TRACKS (\(metadataTracks.count)) ---\n"
        
        for (trackIndex, track) in metadataTracks.enumerated() {
            report += "Metadata track \(trackIndex + 1):\n"
            
            // Format descriptions
            let formatDescs = (try? await track.load(.formatDescriptions)) ?? []
            report += "  Format descriptions: \(formatDescs.count)\n"
            for (descIndex, _) in formatDescs.enumerated() {
                // Skip casting for now due to Swift compiler issues
                report += "    Desc \(descIndex + 1): Format description present\n"
            }
            
            report += "  Note: Timed metadata analysis requires async/await for detailed inspection\n"
        }
        
        report += "\n========================\n"
        #if DEBUG
        print(report)
        #endif
        return report
    }
    
    /// Quick chapter analysis that can be called from the main app for debugging
    nonisolated func debugChapterDetection(for url: URL) {
        #if DEBUG
        print("🔬 DEBUG: Starting chapter detection analysis for \(url.lastPathComponent)")
        #endif

        Task.detached { [weak self] in
            guard let self else { return }

            // First, run the metadata analysis
            let _ = await self.analyzeFileMetadata(for: url)

            // Then try chapter detection
            let chapters = await self.loadChapters(for: url)

            #if DEBUG
            print("🔬 DEBUG: Chapter detection summary:")
            #endif
            #if DEBUG
            print("🔬   Total chapters found: \(chapters.count)")
            #endif
            for (index, chapter) in chapters.enumerated() {
                #if DEBUG
                print("🔬   Chapter \(index + 1): '\(chapter.title ?? "Untitled")' at \(String(format: "%.1f", chapter.time))s")
                #endif
            }

            if chapters.isEmpty {
                #if DEBUG
                print("🔬 DEBUG: ❌ No chapters detected. This file will use time-based segmentation.")
                #endif
                #if DEBUG
                print("🔬 DEBUG: Consider using the metadata analysis above to see if there are any chapter-like elements that could be parsed.")
                #endif
            } else {
                #if DEBUG
                print("🔬 DEBUG: ✅ Chapters detected successfully!")
                #endif
            }
        }
    }

    nonisolated func loadChapters(for url: URL) async -> [ChapterInfo] {
        // Check simple cache first to avoid expensive AVURLAsset operations
        let cachedInfo = await chapterCache.get(url)

        if let cachedInfo = cachedInfo {
            // Check if file was modified since caching
            let fileManager = FileManager.default
            do {
                let attributes = try fileManager.attributesOfItem(atPath: url.path)
                let currentModified = attributes[.modificationDate] as? Date

                if let cachedModified = cachedInfo.lastModified,
                   let fileModified = currentModified,
                   fileModified > cachedModified {
                    // File modified, remove from cache
                    await chapterCache.remove(url)
                    #if DEBUG
                    print("🔄 Chapter cache invalidated for \(url.lastPathComponent) (file modified)")
                    #endif
                } else {
                    #if DEBUG
                    print("🔍 AudioManager loading chapters from: \(url.lastPathComponent) (cache hit)")
                    #endif
                    return cachedInfo.chapters
                }
            } catch {
                // If we can't read file attributes, use cached version anyway
                #if DEBUG
                print("🔍 AudioManager loading chapters from: \(url.lastPathComponent) (cache hit - no file check)")
                #endif
                return cachedInfo.chapters
            }
        }

        #if DEBUG
        print("🔍 AudioManager loading chapters from: \(url.lastPathComponent) (cache miss - parsing metadata)")
        #endif
        let asset = AVURLAsset(url: url)
        var chapters: [ChapterInfo] = []
        let preferred = Locale.preferredLanguages
        let langs = preferred.isEmpty ? ["en"] : preferred

        // Method 1: Try chapter metadata groups (QuickTime/MP4 style) - enhanced version
        chapters = await loadChaptersFromMetadataGroupsEnhanced(asset: asset, languages: langs)
        if !chapters.isEmpty {
            #if DEBUG
            print("✅ Found \(chapters.count) chapters via enhanced metadata groups")
            #endif
            return await finalizeChapters(chapters, url: url)
        }

        // Method 2: Try comprehensive metadata search
        chapters = loadChaptersFromComprehensiveMetadata(asset: asset)
        if !chapters.isEmpty {
            #if DEBUG
            print("✅ Found \(chapters.count) chapters via comprehensive metadata search")
            #endif
            return await finalizeChapters(chapters, url: url)
        }

        // Method 3: Parse the Nero `chpl` atom directly.
        //
        // AVFoundation only reports chapters backed by a real text track. Many
        // audiobooks (Audible/AAX conversions, ffmpeg-muxed M4B, m4b-tool) store
        // their chapter list only in `moov/udta/chpl`, so every AVFoundation
        // method above returns nothing and the book looks chapterless.
        chapters = loadChaptersFromNeroChapterList(url: url)
        if !chapters.isEmpty {
            #if DEBUG
            print("✅ Found \(chapters.count) chapters via Nero chpl atom")
            #endif
            return await finalizeChapters(chapters, url: url)
        }

        #if DEBUG
        print("⚠️ No chapters found using any method")
        #endif
        return await finalizeChapters(chapters, url: url)
    }

    nonisolated func loadChaptersAsync(for url: URL) async -> [ChapterInfo] {
        return await loadChapters(for: url)
    }

    nonisolated private func loadChaptersFromMetadataGroupsEnhanced(asset: AVURLAsset, languages: [String]) async -> [ChapterInfo] {
        #if DEBUG
        print("🔍 Enhanced Method 1: Checking chapter metadata groups with multiple language attempts...")
        #endif
        var chapters: [ChapterInfo] = []
        
        // Try with preferred languages first
        var groups = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: languages)) ?? []
        if groups.isEmpty {
            // Try with nil to get any available chapters
            groups = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: [])) ?? []
            #if DEBUG
            print("🔍 Trying with all available languages...")
            #endif
        }
        
        // Also try common language codes that might not be in preferred languages
        if groups.isEmpty {
            let commonLangs = ["en", "und", "zxx", "mul"] // und=undefined, zxx=no linguistic content, mul=multiple
            groups = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: commonLangs)) ?? []
            #if DEBUG
            print("🔍 Trying with common language codes...")
            #endif
        }
        
        #if DEBUG
        print("🔍 Found \(groups.count) chapter metadata groups")
        #endif
        if groups.isEmpty {
            await logChapterMetadataDiagnostics(for: asset)
        }
        
        for (groupIndex, group) in groups.enumerated() {
            let start = CMTimeGetSeconds(group.timeRange.start)
            guard start.isFinite && start >= 0 else {
                #if DEBUG
                print("⚠️ Invalid chapter time \(start) for group \(groupIndex)")
                #endif
                continue
            }
            
            var title: String?
            // Try multiple approaches to get the title
            for item in group.items {
                let stringValue = (try? await item.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines)

                // Method 1: Common key title
                if let key = item.commonKey, key == .commonKeyTitle {
                    if let stringValue, !stringValue.isEmpty {
                        title = stringValue
                        break
                    }
                }
                
                // Method 2: iTunes metadata
                if item.keySpace == .iTunes {
                    if let identifier = item.identifier {
                        if identifier == .iTunesMetadataTrackSubTitle {
                            if let stringValue, !stringValue.isEmpty {
                                title = stringValue
                                break
                            }
                        }
                    }
                }
                
                // Method 3: ID3 metadata  
                if item.keySpace == .id3 {
                    if let stringValue, !stringValue.isEmpty {
                        title = stringValue
                        break
                    }
                }
                
                // Method 4: Any string value as last resort
                if title == nil, let stringValue, !stringValue.isEmpty && stringValue.count > 1 {
                    title = stringValue
                }
            }
            
            // Use extracted title from metadata; only generate fallback if no title found
            // Don't override metadata-provided chapter numbers with array indices
            let chapterTitle = title ?? "Chapter \(groupIndex + 1)"
            chapters.append(ChapterInfo(title: chapterTitle, time: start))
            
            // Log using the actual chapter title, not the array index
            let displayName = title ?? "Chapter \(groupIndex + 1)"
            #if DEBUG
            print("📖 Enhanced Chapter detected: '\(displayName)' at \(String(format: "%.1f", start))s (metadata group index: \(groupIndex))")
            #endif
        }
        
        return chapters
    }

    /// Loads chapters from the container's Nero `chpl` atom.
    ///
    /// Entries frequently carry timings but no titles, in which case they are
    /// numbered sequentially to match the naming used elsewhere in chapter
    /// detection.
    nonisolated private func loadChaptersFromNeroChapterList(url: URL) -> [ChapterInfo] {
        guard let parsed = NeroChapterParser.parseChapters(at: url), !parsed.isEmpty else {
            return []
        }

        return parsed.enumerated().map { index, chapter in
            ChapterInfo(
                title: chapter.title ?? "Chapter \(index + 1)",
                time: chapter.time
            )
        }
    }

    nonisolated private func loadChaptersFromComprehensiveMetadata(asset: AVURLAsset) -> [ChapterInfo] {
        // This method cannot determine actual chapter timestamps from generic metadata.
        // Returning misleading time-0 chapters causes downstream issues (segmentation, UI).
        // Return empty so callers fall back to time-based segmentation.
        #if DEBUG
        print("🔍 Method 2: Comprehensive metadata search skipped (cannot determine chapter times)")
        #endif
        return []
    }

    nonisolated private func logChapterMetadataDiagnostics(for asset: AVURLAsset) async {
        do {
            let locales = try await asset.load(.availableChapterLocales)
            #if DEBUG
            print("🩺 Chapter locales loaded: \(locales.count)")
            #endif
        } catch {
            #if DEBUG
            print("⚠️ Chapter locale load error: \(error.localizedDescription)")
            #endif
        }

        do {
            let metadata = try await asset.load(.metadata)
            #if DEBUG
            print("🩺 Asset metadata loaded: \(metadata.count) items")
            #endif
        } catch {
            #if DEBUG
            print("⚠️ Asset metadata load error: \(error.localizedDescription)")
            #endif
        }
    }
    
    nonisolated private func finalizeChapters(_ chapters: [ChapterInfo], url: URL) async -> [ChapterInfo] {
        let sortedChapters = chapters.sorted { $0.time < $1.time }
        
        // Log chapter details for debugging
        if !sortedChapters.isEmpty {
            #if DEBUG
            print("✅ Final chapter list (\(sortedChapters.count) chapters):")
            #endif
            for (index, chapter) in sortedChapters.enumerated() {
                #if DEBUG
                print("📊 Chapter \(index + 1): '\(chapter.title ?? "Untitled")' at \(String(format: "%.1f", chapter.time))s")
                #endif
            }
        } else {
            #if DEBUG
            print("🚫 No chapters found in \(url.lastPathComponent)")
            #endif
        }
        
        // Cache chapters in AudioManager for fast synchronous access
        let fileManager = FileManager.default
        var lastModified: Date?
        do {
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            lastModified = attributes[.modificationDate] as? Date
        } catch {
            // If we can't read file attributes, that's okay
        }

        let newCachedInfo = AudioChapterCacheInfo(
            chapters: sortedChapters,
            lastModified: lastModified,
            cachedAt: Date()
        )
        await chapterCache.set(newCachedInfo, for: url)
        #if DEBUG
        print("💾 Cached \(sortedChapters.count) chapters for \(url.lastPathComponent)")
        #endif

        // Also cache in PerformanceManager for background tasks
        Task { @MainActor in
            PerformanceManager.shared.cacheChapters(sortedChapters, for: url)
        }
        
        return sortedChapters
    }
}

extension Notification.Name {
    static let audiobookChanged = Notification.Name("audiobookChanged")
    static let audioPlayerStateChanged = Notification.Name("audioPlayerStateChanged")
    static let watchRequestedPlaybackStart = Notification.Name("watchRequestedPlaybackStart")
    static let appDidResumeActive = Notification.Name("appDidResumeActive")
    static let playbackHistoryDidChange = Notification.Name("playbackHistoryDidChange")
    static let playbackItemDidFinishNaturally = Notification.Name("playbackItemDidFinishNaturally")
    static let playbackPositionDidPersist = Notification.Name("playbackPositionDidPersist")
}
