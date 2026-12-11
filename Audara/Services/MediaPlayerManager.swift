import MediaPlayer
import Combine
import UIKit

class MediaPlayerManager: NSObject, ObservableObject {
    static let shared = MediaPlayerManager()

    private var nowPlayingInfo: [String: Any] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var lastNPUpdateAt: Date = .distantPast
    private var lastNPElapsed: TimeInterval = -1
    private var lastNPIsPlaying: Bool? = nil
    private var lastNPRate: Float = -1
    private var lastNPDuration: TimeInterval = -1
    private var lastNPSection: PlaybackSection?
    private var lastNPAudiobookId: UUID? = nil

    private let timelineLock = NSLock()
    private var systemTimeline: SystemPlaybackTimeline?

    func setSystemPlaybackTimeline(_ timeline: SystemPlaybackTimeline?) {
        timelineLock.lock()
        systemTimeline = timeline
        timelineLock.unlock()
    }

    func systemSeekTarget(for elapsed: TimeInterval) -> (playableID: UUID, time: TimeInterval)? {
        guard elapsed.isFinite else { return nil }
        timelineLock.lock()
        let snapshot = systemTimeline
        timelineLock.unlock()
        guard let snapshot, snapshot.section.duration > 0 else { return nil }
        return (snapshot.playableID, snapshot.section.absoluteTime(forElapsed: elapsed))
    }

    override init() {
        super.init()
        #if DEBUG
        print("🎛️ MediaPlayerManager init")
        #endif
        setupRemoteCommands()
        setupNotifications()
    }

    private func setupRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()

        // Play/Pause
        commandCenter.playCommand.isEnabled = true
        commandCenter.playCommand.addTarget { _ in
            Task { @MainActor in
                let didRestore = await PlaybackRestorationCoordinator.shared.restoreAndPlay()
                if !didRestore {
                    AudioManager.shared.play()
                }
            }
            return .success
        }

        commandCenter.pauseCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget { _ in
            Task { @MainActor in
                AudioManager.shared.pause()
            }
            return .success
        }

        // Skip Forward/Backward
        commandCenter.skipForwardCommand.isEnabled = true
        commandCenter.skipForwardCommand.addTarget { _ in
            Task { @MainActor in
                AudioManager.shared.skipForward()
            }
            return .success
        }

        commandCenter.skipBackwardCommand.isEnabled = true
        commandCenter.skipBackwardCommand.addTarget { _ in
            Task { @MainActor in
                AudioManager.shared.skipBackward()
            }
            return .success
        }

        refreshSkipIntervals()

        // Seek via system scrubber (Control Center / Lock Screen / Watch Now Playing)
        commandCenter.changePlaybackPositionCommand.isEnabled = true
        commandCenter.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            // Capture the published range before dispatching; a chapter can change
            // while this callback is waiting for the main actor.
            guard let target = self?.systemSeekTarget(for: positionEvent.positionTime) else { return .commandFailed }
            Task { @MainActor in
                guard AudioManager.shared.currentPlayable?.playableId == target.playableID else { return }
                AudioManager.shared.seek(to: target.time)
            }
            return .success
        }
    }

    func refreshSkipIntervals(forward: TimeInterval? = nil, backward: TimeInterval? = nil) {
        let forwardInterval = max(1, Int(forward ?? AppPreferences.skipForwardInterval()))
        let backwardInterval = max(1, Int(backward ?? AppPreferences.skipBackwardInterval()))
        #if DEBUG
        print("🎛️ Skip intervals updated: forward=\(forwardInterval)s backward=\(backwardInterval)s")
        #endif
        applySkipCommandIntervals(forward: forwardInterval, backward: backwardInterval)
    }

    private func applySkipCommandIntervals(forward: Int, backward: Int) {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: forward)]
        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: backward)]
    }

    private func setupNotifications() {
        NotificationCenter.default.publisher(for: .audioPlayerStateChanged)
            .sink { [weak self] notification in
                if let userInfo = notification.userInfo {
                    let stringUserInfo = userInfo.reduce(into: [String: Any]()) { result, element in
                        if let key = element.key as? String {
                            result[key] = element.value
                        }
                    }
                    Task { @MainActor in
                        self?.updateNowPlayingInfo(stringUserInfo)
                    }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .audiobookChanged)
            .sink { [weak self] notification in
                if let audiobook = notification.object as? Audiobook {
                    Task { @MainActor in
                        self?.updateNowPlayingInfo(for: audiobook)
                    }
                }
            }
            .store(in: &cancellables)
    }

    @MainActor private func updateNowPlayingInfo(_ state: [String: Any]) {
        // Read current engine state, not an asynchronously queued notification's old timeline.
        refreshAudiobookNowPlaying(force: true)
    }

    @MainActor private func updateNowPlayingInfo(for audiobook: Audiobook) {
        guard AudioManager.shared.currentAudiobook?.playableId == audiobook.playableId else { return }
        // A reload of the same book may follow an artwork edit.
        if lastNPAudiobookId == audiobook.playableId { setArtwork(for: audiobook) }
        refreshAudiobookNowPlaying(force: true)
    }

    @MainActor
    func refreshAudiobookNowPlaying(force: Bool = false) {
        let audio = AudioManager.shared
        guard let audiobook = audio.currentAudiobook else { return }
        let section = audio.currentPlaybackSection ?? PlaybackSection(
            start: 0, end: audio.duration.isFinite ? max(0, audio.duration) : 0, title: "", kind: .item
        )
        let elapsed = section.elapsed(at: audio.currentTime)
        let rate = audio.playbackRate
        let isPlaying = audio.isPlaying
        let identityChanged = lastNPAudiobookId != audiobook.playableId
        let sectionChanged = lastNPSection != section
        let now = Date()
        guard force || identityChanged || sectionChanged || lastNPIsPlaying != isPlaying
            || abs(rate - lastNPRate) >= 0.01 || abs(elapsed - lastNPElapsed) >= 0.9
            || now.timeIntervalSince(lastNPUpdateAt) >= 1 else { return }

        if identityChanged {
            nowPlayingInfo = [:]
            setArtwork(for: audiobook)
        }
        nowPlayingInfo[MPMediaItemPropertyTitle] = audiobook.title ?? "Unknown Title"
        nowPlayingInfo[MPMediaItemPropertyArtist] = audiobook.author ?? "Unknown Author"
        nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = section.title
        nowPlayingInfo[MPMediaItemPropertyMediaType] = MPMediaType.audioBook.rawValue
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = section.duration
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? rate : 0.0
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackProgress] = section.progress(at: audio.currentTime)
        if let index = PlaybackSectionTimeline.index(at: audio.currentTime, in: audio.playbackSections) {
            nowPlayingInfo[MPNowPlayingInfoPropertyChapterNumber] = index + 1
            nowPlayingInfo[MPNowPlayingInfoPropertyChapterCount] = audio.playbackSections.count
        } else {
            nowPlayingInfo.removeValue(forKey: MPNowPlayingInfoPropertyChapterNumber)
            nowPlayingInfo.removeValue(forKey: MPNowPlayingInfoPropertyChapterCount)
        }
        setSystemPlaybackTimeline(SystemPlaybackTimeline(playableID: audiobook.playableId, section: section))
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        lastNPUpdateAt = now
        lastNPElapsed = elapsed
        lastNPDuration = section.duration
        lastNPIsPlaying = isPlaying
        lastNPRate = rate
        lastNPAudiobookId = audiobook.playableId
        lastNPSection = section
    }

    // MARK: - Artwork Management

    private func setArtwork(for audiobook: Audiobook) {
        if let data = audiobook.artwork, let image = UIImage(data: data) {
            let size = image.size == .zero ? CGSize(width: 300, height: 300) : image.size
            let artwork = MPMediaItemArtwork(boundsSize: size) { _ in image }
            nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
            #if DEBUG
            print("🎨 Set audiobook album artwork for lock screen")
            #endif
        } else {
            setDefaultArtwork()
        }
    }
    
    private func setDefaultArtwork() {
        // Fallback: no artwork data available.
        // Generate a generic placeholder (no book-specific title/author since we don't have them here).
        let size = CGSize(width: 300, height: 300)
        let renderer = UIGraphicsImageRenderer(size: size)

        let image = renderer.image { context in
            // Draw a deterministic placeholder gradient
            let colors = [UIColor(hue: 0.6, saturation: 0.55, brightness: 0.65, alpha: 1.0).cgColor,
                          UIColor(hue: 0.75, saturation: 0.45, brightness: 0.80, alpha: 1.0).cgColor]
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0.0, 1.0]) else { return }

            context.cgContext.drawLinearGradient(gradient,
                                                start: CGPoint(x: 0, y: 0),
                                                end: CGPoint(x: size.width, y: size.height),
                                                options: [])

            // Draw book icon
            let iconSize = CGSize(width: size.width * 0.35, height: size.height * 0.35)
            let iconRect = CGRect(x: (size.width - iconSize.width) / 2,
                                  y: (size.height - iconSize.height) / 2 - iconSize.height * 0.08,
                                  width: iconSize.width,
                                  height: iconSize.height)

            let symbolConfig = UIImage.SymbolConfiguration(pointSize: iconSize.width, weight: .light)
            if let symbolImage = UIImage(systemName: "book.fill", withConfiguration: symbolConfig) {
                let tinted = symbolImage.withTintColor(.white.withAlphaComponent(0.85), renderingMode: .alwaysOriginal)
                tinted.draw(in: iconRect)
            }
        }

        let artwork = MPMediaItemArtwork(boundsSize: size) { _ in image }
        nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork

        #if DEBUG
        print("🎨 Set default placeholder artwork for lock screen")
        #endif
    }

    func clearNowPlayingInfo() {
        setSystemPlaybackTimeline(nil)
        nowPlayingInfo = [:]
        lastNPAudiobookId = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if DEBUG
        print("📱 Cleared now playing info from lock screen")
        #endif
    }
    
    deinit {
        #if DEBUG
        print("🧹 MediaPlayerManager deinit - cleaning up resources")
        #endif
        cleanupResources()
    }
    
    private func cleanupResources() {
        #if DEBUG
        print("🧹 Starting MediaPlayerManager resource cleanup...")
        #endif
        
        // Clear now playing info
        clearNowPlayingInfo()
        
        // Remove remote command targets
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.skipForwardCommand.removeTarget(nil)
        commandCenter.skipBackwardCommand.removeTarget(nil)
        commandCenter.changePlaybackPositionCommand.removeTarget(nil)
        #if DEBUG
        print("🎛️ Removed remote command targets")
        #endif
        
        // Cancel all Combine subscriptions
        cancellables.removeAll()
        #if DEBUG
        print("🔗 Cancelled Combine subscriptions")
        #endif
        
        // Clear metadata
        nowPlayingInfo.removeAll()
        #if DEBUG
        print("🗑️ Cleared metadata cache")
        #endif
        
        #if DEBUG
        print("✅ MediaPlayerManager resource cleanup completed")
        #endif
    }
}
