import MediaPlayer
import UIKit
import Combine
import Foundation

class WatchMediaPlayerManager: NSObject, ObservableObject {
    static let shared = WatchMediaPlayerManager()

    private var nowPlayingInfo: [String: Any] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var isActive = false

    override init() {
        super.init()
        Log.info("🎵 WatchMediaPlayerManager initialized")
    }

    deinit {
        Log.info("🧹 WatchMediaPlayerManager deinit - cleaning up resources")
        deactivate()
    }

    // MARK: - Lifecycle Management

    func activate() {
        guard !isActive else {
            Log.info("⌚️ WatchMediaPlayerManager already active")
            return
        }

        isActive = true
        Log.info("⌚️ WatchMediaPlayerManager activated for local playback")
        setupRemoteCommands()
        setupNotifications()
    }

    func deactivate() {
        guard isActive else { return }

        isActive = false
        Log.info("⌚️ WatchMediaPlayerManager deactivated")
        clearNowPlayingInfo()
        cancellables.removeAll()
        removeRemoteCommandTargets()
    }

    // MARK: - Remote Commands Setup

    private func setupRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()

        // Play Command
        commandCenter.playCommand.isEnabled = true
        commandCenter.playCommand.addTarget { [weak self] _ in
            Log.audio("⌚️ Remote play command received")
            WatchAudioManager.shared.play()
            return .success
        }

        // Pause Command
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            Log.audio("⌚️ Remote pause command received")
            WatchAudioManager.shared.pause()
            return .success
        }

        // Skip Forward Command
        commandCenter.skipForwardCommand.isEnabled = true
        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: WatchAudioManager.shared.recommendedSkipForwardInterval)]
        commandCenter.skipForwardCommand.addTarget { [weak self] _ in
            Log.audio("⌚️ Remote skip forward command received")
            WatchAudioManager.shared.skipForward(WatchAudioManager.shared.recommendedSkipForwardInterval)
            return .success
        }

        // Skip Backward Command
        commandCenter.skipBackwardCommand.isEnabled = true
        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: WatchAudioManager.shared.recommendedSkipBackwardInterval)]
        commandCenter.skipBackwardCommand.addTarget { [weak self] _ in
            Log.audio("⌚️ Remote skip backward command received")
            WatchAudioManager.shared.skipBackward(WatchAudioManager.shared.recommendedSkipBackwardInterval)
            return .success
        }

        // Disable seek command to avoid conflicts (similar to iOS implementation)
        commandCenter.changePlaybackPositionCommand.isEnabled = false

        Log.info("⌚️ Remote commands configured for Watch playback")
    }

    private func removeRemoteCommandTargets() {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.skipForwardCommand.removeTarget(nil)
        commandCenter.skipBackwardCommand.removeTarget(nil)
        Log.info("⌚️ Remote command targets removed")
    }

    // MARK: - Notification Handling

    private func setupNotifications() {
        // Listen for state changes from WatchAudioManager
        NotificationCenter.default.publisher(for: .watchAudioPlayerStateChanged)
            .sink { [weak self] notification in
                guard let self = self, self.isActive else { return }

                if let userInfo = notification.userInfo {
                    // Convert [AnyHashable: Any] to [String: Any]
                    let stringUserInfo = userInfo.compactMapValues { $0 }
                        .reduce(into: [String: Any]()) { result, element in
                            if let key = element.key as? String {
                                result[key] = element.value
                            }
                        }
                    Task { @MainActor in
                        self.updateNowPlayingInfo(stringUserInfo)
                    }
                }
            }
            .store(in: &cancellables)

        Log.info("⌚️ Notification observers set up for Watch MediaPlayer")
    }

    // MARK: - Now Playing Info Management

    @MainActor
    private func updateNowPlayingInfo(_ state: [String: Any]) {
        guard isActive else { return }

        let episode = state["episode"] as? WatchEpisode
        let audiobook = state["audiobook"] as? WatchAudiobook

        guard episode != nil || audiobook != nil else {
            Log.error("⌚️ Missing episode/audiobook in state update")
            return
        }

        // Basic metadata
        if let episode {
            nowPlayingInfo[MPMediaItemPropertyTitle] = episode.title
            nowPlayingInfo[MPMediaItemPropertyArtist] = episode.podcastTitle
            nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = "Podcast"
            nowPlayingInfo[MPMediaItemPropertyMediaType] = MPMediaType.podcast.rawValue
            configureSkipCommandIntervals(isEpisode: true)
            setDefaultArtwork(systemName: "mic.fill")
        } else if let audiobook {
            nowPlayingInfo[MPMediaItemPropertyTitle] = audiobook.title
            nowPlayingInfo[MPMediaItemPropertyArtist] = audiobook.author
            nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = "Audiobook"
            nowPlayingInfo[MPMediaItemPropertyMediaType] = MPMediaType.audioBook.rawValue
            configureSkipCommandIntervals(isEpisode: false)
            setDefaultArtwork(systemName: "book.fill")
        }

        // Playback state
        let elapsed = state["currentTime"] as? TimeInterval ?? 0
        let duration = state["duration"] as? TimeInterval ?? 0
        let rate = state["playbackRate"] as? Float ?? 1.0
        let isPlaying = state["isPlaying"] as? Bool ?? false

        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? rate : 0.0

        // Progress information
        if duration > 0 {
            let progress = elapsed / duration
            nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackProgress] = progress
        }

        // Update the system
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        ComplicationController.updatePlaybackState(
            isPlaying: isPlaying,
            progress: duration > 0 ? elapsed / duration : 0.0,
            title: (episode?.title) ?? audiobook?.title
        )

        let title = (episode?.title) ?? audiobook?.title ?? "Unknown"
        Log.debug("⌚️ Updated Now Playing info: '\(title)' - \(String(format: "%.1f", elapsed))s/\(String(format: "%.1f", duration))s")
    }

    private func configureSkipCommandIntervals(isEpisode: Bool) {
        let commandCenter = MPRemoteCommandCenter.shared()
        let forward = isEpisode ? 30.0 : 15.0
        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: forward)]
        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: 15.0)]
    }

    private func setDefaultArtwork(systemName: String) {
        // Use a default audiobook artwork for watchOS
        // Since watchOS has limited graphics capabilities, we'll use a simple colored square
        let size = CGSize(width: 200, height: 200)

        #if os(watchOS)
        // Create a simple colored artwork for watchOS
        let artwork = MPMediaItemArtwork(boundsSize: size) { _ in
            // Create a simple colored image for default artwork
            return UIImage(systemName: systemName) ?? UIImage()
        }
        nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
        #endif
    }

    // MARK: - Public Interface

    func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        nowPlayingInfo.removeAll()
        ComplicationController.clearPlaybackState()
        Log.info("⌚️ Now Playing info cleared")
    }

    func updatePlaybackState(isPlaying: Bool, currentTime: TimeInterval, duration: TimeInterval, rate: Float) {
        guard isActive else { return }

        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? rate : 0.0

        if duration > 0 {
            let progress = currentTime / duration
            nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackProgress] = progress
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        ComplicationController.updatePlaybackState(
            isPlaying: isPlaying,
            progress: duration > 0 ? currentTime / duration : 0.0,
            title: nowPlayingInfo[MPMediaItemPropertyTitle] as? String
        )
    }
}

// MARK: - Notification Extension

extension Notification.Name {
    static let watchAudioPlayerStateChanged = Notification.Name("watchAudioPlayerStateChanged")
}
