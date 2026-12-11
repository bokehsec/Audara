import Testing
import Foundation
import Combine
@testable import AudaraWatchApp_Watch_App

/// Remote-mode responsiveness fixes (2026-10-31): download progress must not move the
/// playback bar, and stale phone updates must not undo a Play/Pause tap.
@Suite(.serialized)
struct WatchRemoteConnectionTests {
    @Test
    func transferBookkeepingActionsAreRecognised() {
        for action in ["transferProgress", "transferQueued", "transferStarted", "transferCompleted",
                       "transferFinished", "transferError", "transferFailed", "segmentProgress",
                       "segmentManifest", "episodeTransferQueued", "episodeTransferProgress"] {
            #expect(WatchViewModel.isTransferBookkeepingAction(action), "\(action)")
        }
        for action in ["playbackStatus", "timeUpdate", "requestStatus", "play", "unknown"] {
            #expect(!WatchViewModel.isTransferBookkeepingAction(action), "\(action)")
        }
    }

    @Test
    func remotePlayDecisionWithoutIntentApplies() {
        #expect(WatchViewModel.remotePlayDecision(incoming: false, intent: nil, elapsed: 0, grace: 2.5) == .apply(clearIntent: false))
    }

    @Test
    func remotePlayDecisionIgnoresContradictionInsideGrace() {
        #expect(WatchViewModel.remotePlayDecision(incoming: false, intent: true, elapsed: 0.2, grace: 2.5) == .ignore)
    }

    @Test
    func remotePlayDecisionConfirmationClearsIntent() {
        #expect(WatchViewModel.remotePlayDecision(incoming: true, intent: true, elapsed: 0.2, grace: 2.5) == .apply(clearIntent: true))
    }

    @Test
    func remotePlayDecisionContradictionAfterGraceApplies() {
        #expect(WatchViewModel.remotePlayDecision(incoming: false, intent: true, elapsed: 3.0, grace: 2.5) == .apply(clearIntent: true))
    }

    @Test @MainActor
    func staleTickDoesNotRevertOptimisticPlay() {
        let viewModel = WatchViewModel()
        viewModel.mode = .remote
        viewModel.isPlaying = true
        viewModel.beginRemotePlayIntent(true)

        viewModel.processTickMessage([
            "lane": "playbackTick",
            "isPlaying": false,
            "currentTime": 761.8,
            "duration": 1192.0,
            "sentAt": Date().timeIntervalSince1970
        ])

        #expect(viewModel.isPlaying == true)
        #expect(viewModel.pendingRemotePlayIntent == true)

        viewModel.processTickMessage([
            "lane": "playbackTick",
            "isPlaying": true,
            "currentTime": 762.0,
            "duration": 1192.0,
            "sentAt": Date().timeIntervalSince1970
        ])
        #expect(viewModel.isPlaying == true)
        #expect(viewModel.pendingRemotePlayIntent == nil)
        viewModel.clearRemotePlayIntent()
    }

    @Test @MainActor
    func transferProgressDoesNotMovePlaybackProgress() {
        let viewModel = WatchViewModel()
        viewModel.mode = .remote
        viewModel.progress = 0.25

        viewModel.processLegacyMessage([
            "action": "transferProgress",
            "audiobookId": UUID().uuidString,
            "progress": 0.72,
            "bookProgress": 0.42,
            "segmentIndex": 26,
            "totalSegments": 63,
            "completedSegments": 26
        ])

        #expect(viewModel.progress == 0.25)
    }

    // MARK: - Stale commands, revert, launch context, clock (2026-11-05)

    @Test @MainActor
    func liveTransportCommandsAreNotBackgroundDeliverable() {
        let viewModel = WatchViewModel()
        for action in ["play", "pause", "playPause", "skipForward", "skipBackward", "seek"] {
            #expect(!viewModel.isBackgroundDeliverableAction(action), "\(action)")
            #expect(WatchViewModel.liveTransportActions.contains(action), "\(action)")
        }
        #expect(viewModel.isBackgroundDeliverableAction("updatePosition"))
    }

    @Test
    func failedTransportRestoresPreTapState() {
        #expect(WatchViewModel.playingStateAfterFailedTransport(action: "play", currentlyPlaying: true) == false)
        #expect(WatchViewModel.playingStateAfterFailedTransport(action: "pause", currentlyPlaying: false) == true)
        #expect(WatchViewModel.playingStateAfterFailedTransport(action: "playPause", currentlyPlaying: true) == false)
    }

    @Test @MainActor
    func failedRemotePlayRevertsOptimisticState() {
        let viewModel = WatchViewModel()
        viewModel.mode = .remote
        viewModel.isPlaying = true
        viewModel.anchorIsPlaying = true
        viewModel.beginRemotePlayIntent(true)

        viewModel.handleSendMessageError(
            message: ["action": "play"],
            error: NSError(domain: "WCSession", code: -2)
        )

        #expect(viewModel.isPlaying == false)
        #expect(viewModel.anchorIsPlaying == false)
        #expect(viewModel.pendingRemotePlayIntent == nil)
    }

    @Test @MainActor
    func failedRemotePauseRevertsToPlaying() {
        let viewModel = WatchViewModel()
        viewModel.mode = .remote
        viewModel.isPlaying = false
        viewModel.anchorIsPlaying = false
        viewModel.beginRemotePlayIntent(false)

        viewModel.handleSendMessageError(
            message: ["action": "pause"],
            error: NSError(domain: "WCSession", code: -2)
        )

        #expect(viewModel.isPlaying == true)
        #expect(viewModel.anchorIsPlaying == true)
        #expect(viewModel.pendingRemotePlayIntent == nil)
        viewModel.clearRemotePlayIntent()
    }

    @Test @MainActor
    func staleLaunchContextIsPresentedPaused() {
        let now = Date()
        let old = now.timeIntervalSince1970 - 3600
        let stale = WatchViewModel.contextForLaunch(
            ["isPlaying": true, "currentTime": 42.0, "sentAt": old, "playback": ["isPlaying": true]],
            now: now
        )
        #expect(stale["isPlaying"] as? Bool == false)
        #expect((stale["playback"] as? [String: Any])?["isPlaying"] as? Bool == false)
        #expect(stale["currentTime"] as? Double == 42.0)

        let undated = WatchViewModel.contextForLaunch(["isPlaying": true], now: now)
        #expect(undated["isPlaying"] as? Bool == false)
    }

    @Test @MainActor
    func freshLaunchContextIsUnchanged() {
        let now = Date()
        let fresh = WatchViewModel.contextForLaunch(
            ["isPlaying": true, "sentAt": now.timeIntervalSince1970 - 5],
            now: now
        )
        #expect(fresh["isPlaying"] as? Bool == true)
    }

    @Test @MainActor
    func playbackClockPublishesOnlyOnChange() {
        let clock = WatchPlaybackClock()
        var publishCount = 0
        let cancellable = clock.objectWillChange.sink { _ in publishCount += 1 }

        clock.update(progress: 0.5, formattedTime: "1:00")
        #expect(publishCount == 2)
        clock.update(progress: 0.5, formattedTime: "1:00")
        #expect(publishCount == 2)
        _ = cancellable
    }

    @Test @MainActor
    func tickProgressDoesNotRepublishViewModel() {
        let viewModel = WatchViewModel()
        var publishCount = 0
        let cancellable = viewModel.objectWillChange.sink { _ in publishCount += 1 }

        viewModel.progress = 0.4
        viewModel.formattedTime = "2:00"
        #expect(viewModel.playbackClock.progress == 0.4)
        #expect(viewModel.playbackClock.formattedTime == "2:00")
        #expect(publishCount == 0)

        viewModel.setChapterIndex(0)
        #expect(publishCount == 0)
        viewModel.setChapterIndex(3)
        #expect(publishCount == 1)
        _ = cancellable
    }
}
