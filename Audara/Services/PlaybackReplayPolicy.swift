import CoreData

/// Saving a playback position for a finished book or played episode.
///
/// A finished item that is played again starts from the beginning (see
/// `Audiobook.shouldRestartCompletedPlayback`). Once real progress is saved while it plays,
/// it is in progress again: no longer finished/played, so it returns to Continue Listening
/// like any other in-progress item.
enum PlaybackReplayPolicy {
    static func applyPlaybackPosition(_ position: TimeInterval, to object: NSManagedObject, whilePlaying: Bool) {
        if let audiobook = object as? Audiobook {
            audiobook.currentTime = position
            if whilePlaying, audiobook.isCompleted, isRealProgress(position, bookDuration: audiobook.duration) {
                audiobook.isCompleted = false
            }
        } else if let episode = object as? Episode {
            episode.currentTime = position
            if whilePlaying, episode.isPlayed, position > 0,
               !PlaybackCompletionPolicy.isComplete(currentTime: position, duration: episode.duration) {
                episode.isPlayed = false
            }
        }
    }

    /// Past the start and short of the very end (a position parked at the end is "finished").
    private static func isRealProgress(_ position: TimeInterval, bookDuration duration: TimeInterval) -> Bool {
        guard position.isFinite, position > 0 else { return false }
        guard duration.isFinite, duration > 0 else { return true }
        return position < duration - 1
    }
}
