import Foundation

enum PlaybackCompletionPolicy {
    static let podcastCompletionThreshold: Double = 0.95

    static func isComplete(currentTime: TimeInterval, duration: TimeInterval) -> Bool {
        guard duration > 0 else { return false }
        return currentTime / duration >= podcastCompletionThreshold
    }
}
