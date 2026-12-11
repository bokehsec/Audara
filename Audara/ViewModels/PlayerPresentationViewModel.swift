import Foundation
import SwiftUI

enum PlayerPresentationState {
    case hidden
    case mini
    case expanded
}

@MainActor
@Observable
class PlayerPresentationViewModel {
    var presentationState: PlayerPresentationState = .hidden
    var previewEpisode: Episode?

    private(set) var activeInteractionId: UUID?

    /// Whether the full player's artwork should morph from the mini player's artwork.
    /// True only when the mini player has been settled on screen; a freshly inserted
    /// (or still animating) mini player is a bad matched-geometry source and leaves the
    /// player's artwork stuck as a clipped tile for the whole transition.
    private(set) var artworkTransitionEnabled = false
    private var miniPlayerShownAt: Date?

    /// A mini player younger than this is still running its insertion animation.
    static let miniPlayerSettleInterval: TimeInterval = 0.6
    private var hasRecordedPlayerPresented = false

    var showFullScreenPlayer: Bool {
        presentationState == .expanded
    }

    func showMiniPlayer(now: Date = Date()) {
        if presentationState != .mini { miniPlayerShownAt = now }
        presentationState = .mini
    }

    func hideMiniPlayer() {
        miniPlayerShownAt = nil
        presentationState = .hidden
    }

    /// The person tapped the visible mini player, so it is a valid artwork source.
    func expandFromMini(interactionId: UUID? = nil) {
        presentExpanded(interactionId: interactionId, artworkTransition: true)
    }

    func collapseExpandedToMini(completion: (() -> Void)? = nil) {
        dismissFullScreenPlayer(completion: completion)
    }

    /// Presents the player from a button elsewhere (a detail sheet, a list row, a playlist).
    /// The artwork only morphs from the mini player if that has been on screen long enough.
    func presentFullScreenPlayer(interactionId: UUID? = nil, now: Date = Date()) {
        presentExpanded(interactionId: interactionId, artworkTransition: isMiniPlayerSettled(now: now))
    }

    func isMiniPlayerSettled(now: Date = Date()) -> Bool {
        guard presentationState == .mini, let shownAt = miniPlayerShownAt else { return false }
        return now.timeIntervalSince(shownAt) >= Self.miniPlayerSettleInterval
    }

    private func presentExpanded(interactionId: UUID? = nil, artworkTransition: Bool) {
        artworkTransitionEnabled = artworkTransition
        activeInteractionId = interactionId
        hasRecordedPlayerPresented = false
        PerformanceLogger.shared.recordStage(interactionId, stageName: "player_present_requested")
        PerformanceLogger.shared.recordPodcastStartupStage("player_present_requested")
        presentationState = .expanded
    }

    func dismissFullScreenPlayer(completion: (() -> Void)? = nil) {
        activeInteractionId = nil
        hasRecordedPlayerPresented = false
        miniPlayerShownAt = Date()
        presentationState = .mini
        if let completion {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                completion()
            }
        }
    }

    func showEpisodePreview(_ episode: Episode) {
        previewEpisode = episode
    }

    func dismissEpisodePreview() {
        previewEpisode = nil
    }

    func markPlayerPresentedIfNeeded() {
        guard let interactionId = activeInteractionId, !hasRecordedPlayerPresented else { return }
        hasRecordedPlayerPresented = true
        PerformanceLogger.shared.recordStage(interactionId, stageName: "player_presented")
        PerformanceLogger.shared.recordPodcastStartupStage("player_presented")
    }

    func handleEpisodePreviewGestureEnd(offset: CGFloat, predictedOffset: CGFloat, velocity: CGFloat, screenHeight: CGFloat) {
        if handlePullDownGestureEnd(offset: offset, predictedOffset: predictedOffset, velocity: velocity, screenHeight: screenHeight) {
            dismissEpisodePreview()
        }
    }

    /// Episode preview keeps its established pull-down thresholds.
    private func handlePullDownGestureEnd(offset: CGFloat, predictedOffset: CGFloat, velocity: CGFloat, screenHeight: CGFloat) -> Bool {
        if velocity < 50 { return false }
        if velocity > 800 { return true }
        let minOffset = screenHeight * 0.20
        guard offset > minOffset else { return false }
        let threshold = screenHeight * 0.40
        return predictedOffset > threshold
    }

}
