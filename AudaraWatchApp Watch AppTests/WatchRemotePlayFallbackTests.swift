import Foundation
import Testing
import WatchConnectivity
@testable import AudaraWatchApp_Watch_App

/// A Play tap in remote mode that cannot reach the iPhone starts the Watch's own copy when there is one.
@Suite(.serialized)
struct WatchRemotePlayFallbackTests {
    private typealias Fallback = WatchRemotePlayFallback

    private let episodeID = UUID()
    private let bookID = UUID()

    private func play(_ id: UUID, type: String, action: String = "play", at timestamp: Double = 100.0) -> [String: Any] {
        ["action": action, "contentId": id.uuidString, "contentType": type, "timestamp": timestamp]
    }

    private func decide(
        _ message: [String: Any],
        trigger: Fallback.Trigger = .sendFailed,
        remote: Bool = true,
        playing: Bool = true,
        intent: Bool? = true,
        fallback: Fallback.Item? = nil,
        now: TimeInterval = 101,
        localEpisode: Bool = false,
        localBook: Bool = false
    ) -> Fallback.Decision {
        Fallback.decide(
            message: message, trigger: trigger, isRemoteMode: remote, currentlyPlaying: playing,
            intent: intent, fallbackItem: fallback, now: now,
            hasLocalEpisode: { _ in localEpisode }, hasLocalAudiobook: { _ in localBook }
        )
    }

    // MARK: - Decision

    @Test
    func episodeWithLocalFileStartsLocallyForEveryTrigger() {
        for trigger in [Fallback.Trigger.noSession, .unreachable, .heldWindowExpired, .sendFailed] {
            #expect(decide(play(episodeID, type: "podcastEpisode"), trigger: trigger, localEpisode: true)
                    == .startLocally(.episode(episodeID)), Comment(rawValue: "\(trigger)"))
        }
    }

    @Test
    func audiobookWithLocalFileStartsLocallyForEveryTrigger() {
        for trigger in [Fallback.Trigger.noSession, .unreachable, .heldWindowExpired, .sendFailed] {
            #expect(decide(play(bookID, type: "audiobook"), trigger: trigger, localBook: true)
                    == .startLocally(.audiobook(bookID)), Comment(rawValue: "\(trigger)"))
        }
    }

    @Test
    func withoutLocalFileTheTapIsRevertedAsBefore() {
        #expect(decide(play(episodeID, type: "podcastEpisode"), localBook: true) == .skip(.noLocalFile))
        #expect(decide(play(bookID, type: "audiobook"), localEpisode: true) == .skip(.noLocalFile))
    }

    @Test
    func pauseSkipAndSeekNeverFallBack() {
        for action in ["pause", "skipForward", "skipBackward", "seek"] {
            #expect(decide(play(episodeID, type: "podcastEpisode", action: action), localEpisode: true)
                    == .skip(.notAPlayCommand), Comment(rawValue: action))
        }
    }

    @Test
    func playPauseFallsBackOnlyWhenItMeantPlay() {
        let message = play(episodeID, type: "podcastEpisode", action: "playPause")
        #expect(decide(message, playing: true, localEpisode: true) == .startLocally(.episode(episodeID)))
        #expect(decide(message, playing: false, localEpisode: true) == .skip(.notAPlayCommand))
    }

    @Test
    func localModeOrLaterPauseTapSkipsTheFallback() {
        let message = play(episodeID, type: "podcastEpisode")
        #expect(decide(message, remote: false, localEpisode: true) == .skip(.notRemoteMode))
        #expect(decide(message, intent: false, localEpisode: true) == .skip(.userNoLongerWantsPlay))
        #expect(decide(message, intent: nil, localEpisode: true) == .startLocally(.episode(episodeID)))
    }

    @Test
    func itemFallsBackToTheShownRemoteItemWhenThePayloadHasNone() {
        let bare: [String: Any] = ["action": "play"]
        #expect(decide(bare, fallback: .audiobook(bookID), localBook: true) == .startLocally(.audiobook(bookID)))
        #expect(decide(bare, fallback: nil, localBook: true) == .skip(.noItem))
        #expect(Fallback.item(contentID: "nonsense", contentType: "audiobook") == nil)
        #expect(Fallback.item(contentID: episodeID.uuidString, contentType: "none") == nil)
    }

    // MARK: - View model

    @MainActor
    private func makeEpisodeFile(_ id: UUID) throws -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("episode_\(id.uuidString).mp3")
        try Data(repeating: 0, count: 64).write(to: url)
        return url
    }

    @Test @MainActor
    func noLocalFileKeepsRemoteModeAndTheIntent() {
        let viewModel = WatchViewModel()
        viewModel.mode = .remote
        viewModel.isPlaying = true
        viewModel.beginRemotePlayIntent(true)
        let message = play(episodeID, type: "podcastEpisode", at: Date().timeIntervalSince1970)

        let started = viewModel.startLocalFallbackForFailedPlay(message, trigger: .sendFailed)

        #expect(!started)
        #expect(viewModel.mode == .remote)
        #expect(viewModel.pendingRemotePlayIntent == true)
        viewModel.clearRemotePlayIntent()
    }

    @Test @MainActor
    func episodeFallbackStartsLocallyFromTheNewerPositionAndCancelsTheHeldPlay() throws {
        let id = UUID()
        let url = try makeEpisodeFile(id)
        let defaults = UserDefaults.standard
        let listKey = "iphone_continue_listening"
        let previousList = defaults.object(forKey: listKey)
        defer {
            try? FileManager.default.removeItem(at: url)
            defaults.removeObject(forKey: WatchEpisodePositionResolver.positionKey(id))
            defaults.removeObject(forKey: WatchEpisodePositionResolver.updatedAtKey(id))
            if let previousList { defaults.set(previousList, forKey: listKey) } else { defaults.removeObject(forKey: listKey) }
        }
        defaults.set(100.0, forKey: WatchEpisodePositionResolver.positionKey(id))
        defaults.set(1_000.0, forKey: WatchEpisodePositionResolver.updatedAtKey(id))
        defaults.set([["id": id.uuidString, "contentType": "podcastEpisode", "position": 600.0, "positionUpdatedAt": 2_000.0]], forKey: listKey)

        let viewModel = WatchViewModel()
        viewModel.audioManager.markEpisodeFilePresent(id)
        viewModel.mode = .remote
        viewModel.isPlaying = true
        viewModel.beginRemotePlayIntent(true)
        let message = play(id, type: "podcastEpisode", at: Date().timeIntervalSince1970)
        // A play tapped earlier is still held; it must not be replayed after the takeover.
        viewModel.heldTransport.hold(message, now: Date().timeIntervalSince1970)

        let started = viewModel.startLocalFallbackForFailedPlay(message, trigger: .heldWindowExpired)

        #expect(started)
        #expect(viewModel.mode == .local)
        #expect(viewModel.pendingRemotePlayIntent == nil)
        #expect(viewModel.heldTransport.isEmpty)
        #expect(defaults.double(forKey: WatchEpisodePositionResolver.positionKey(id)) == 600)
    }

    @Test @MainActor
    func watchPositionWinsWhenItIsNewer() throws {
        let id = UUID()
        let url = try makeEpisodeFile(id)
        let defaults = UserDefaults.standard
        let listKey = "iphone_continue_listening"
        let previousList = defaults.object(forKey: listKey)
        defer {
            try? FileManager.default.removeItem(at: url)
            defaults.removeObject(forKey: WatchEpisodePositionResolver.positionKey(id))
            defaults.removeObject(forKey: WatchEpisodePositionResolver.updatedAtKey(id))
            if let previousList { defaults.set(previousList, forKey: listKey) } else { defaults.removeObject(forKey: listKey) }
        }
        defaults.set(900.0, forKey: WatchEpisodePositionResolver.positionKey(id))
        defaults.set(5_000.0, forKey: WatchEpisodePositionResolver.updatedAtKey(id))
        defaults.set([["id": id.uuidString, "contentType": "podcastEpisode", "position": 600.0, "positionUpdatedAt": 2_000.0]], forKey: listKey)

        let viewModel = WatchViewModel()
        viewModel.audioManager.markEpisodeFilePresent(id)
        viewModel.mode = .remote
        viewModel.isPlaying = true
        viewModel.beginRemotePlayIntent(true)

        #expect(viewModel.startLocalFallbackForFailedPlay(play(id, type: "podcastEpisode", at: Date().timeIntervalSince1970), trigger: .sendFailed))
        #expect(defaults.double(forKey: WatchEpisodePositionResolver.positionKey(id)) == 900)
    }

    @Test
    func aFailureReportedLongAfterTheTapStartsNothing() {
        #expect(decide(play(episodeID, type: "podcastEpisode"), now: 100 + Fallback.maxTapAge + 1, localEpisode: true)
                == .skip(.tapTooOld))
        #expect(decide(play(episodeID, type: "podcastEpisode"), trigger: .heldWindowExpired, now: 105.5, localEpisode: true)
                == .startLocally(.episode(episodeID)))
    }

    @Test
    func onlyErrorsThatMeanTheCommandNeverLeftCountAsNonDelivery() {
        #expect(Fallback.isNonDeliveryError(domain: WCError.errorDomain, code: WCError.Code.notReachable.rawValue))
        #expect(!Fallback.isNonDeliveryError(domain: WCError.errorDomain, code: WCError.Code.messageReplyTimedOut.rawValue))
        #expect(!Fallback.isNonDeliveryError(domain: WCError.errorDomain, code: WCError.Code.messageReplyFailed.rawValue))
        #expect(!Fallback.isNonDeliveryError(domain: "Other", code: WCError.Code.notReachable.rawValue))
    }
}
