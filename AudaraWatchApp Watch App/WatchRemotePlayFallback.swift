import Foundation
import WatchConnectivity

/// Decides what a Play tap does when the Watch shows the iPhone's player (remote mode) but the
/// command cannot be delivered to the iPhone.
///
/// When the shown item (podcast episode or audiobook) is also stored on the Watch, the Watch
/// starts it itself, right away, through the same paths a user-initiated local start uses (so the
/// start position is the newer of the iPhone's and the Watch's). Otherwise the tap is reverted and
/// "iPhone not reachable" is shown, as before. Pause, skip and seek never fall back.
enum WatchRemotePlayFallback {
    /// Why the command could not be delivered. All of them fall back immediately: the held-transport
    /// window (5 s) has already been waited out by `heldWindowExpired`, and a failed `sendMessage`
    /// (reachability flapping) must not wait any longer.
    enum Trigger: String {
        case noSession
        case unreachable
        case heldWindowExpired
        case sendFailed
    }

    enum Item: Equatable {
        case episode(UUID)
        case audiobook(UUID)

        var id: UUID {
            switch self {
            case .episode(let id), .audiobook(let id): return id
            }
        }

        var label: String {
            switch self {
            case .episode: return "episode"
            case .audiobook: return "audiobook"
            }
        }
    }

    enum SkipReason: String {
        case notRemoteMode
        case notAPlayCommand
        case userNoLongerWantsPlay
        case noItem
        case noLocalFile
        case tapTooOld
    }

    /// A failure reported later than this after the tap no longer starts anything: the user has
    /// moved on (the held-transport window is 5 s, so its expiry still qualifies).
    static let maxTapAge: TimeInterval = 8

    /// WatchConnectivity errors that mean the command never left the Watch. A reply timeout or a
    /// failed reply does not qualify: the iPhone may have received the command and be starting
    /// playback, so the Watch must not start as well.
    static let nonDeliveryErrorCodes: Set<Int> = [
        WCError.Code.notReachable.rawValue,
        WCError.Code.sessionNotActivated.rawValue,
        WCError.Code.sessionInactive.rawValue,
        WCError.Code.deviceNotPaired.rawValue,
    ]

    static func isNonDeliveryError(domain: String, code: Int) -> Bool {
        domain == WCError.errorDomain && nonDeliveryErrorCodes.contains(code)
    }

    enum Decision: Equatable {
        case startLocally(Item)
        case skip(SkipReason)
    }

    /// Whether a failed command was a Play tap. "playPause" (older flow) has no intent: it was a
    /// play when the optimistic state now says playing.
    static func isPlayCommand(action: String, currentlyPlaying: Bool) -> Bool {
        switch action {
        case "play": return true
        case "playPause": return currentlyPlaying
        default: return false
        }
    }

    /// The item a transport command was about (`contentId`/`contentType` of the command payload).
    static func item(contentID: String?, contentType: String?) -> Item? {
        guard let contentID, let id = UUID(uuidString: contentID) else { return nil }
        switch contentType {
        case "podcastEpisode": return .episode(id)
        case "audiobook": return .audiobook(id)
        default: return nil
        }
    }

    /// - Parameters:
    ///   - intent: the pending tap intent (`pendingRemotePlayIntent`); `false` means the user has
    ///     tapped pause since, so a late failure of the earlier play must not start anything.
    ///   - message: the failed command.
    static func decide(
        message: [String: Any],
        trigger: Trigger,
        isRemoteMode: Bool,
        currentlyPlaying: Bool,
        intent: Bool?,
        fallbackItem: Item?,
        now: TimeInterval = Date().timeIntervalSince1970,
        hasLocalEpisode: (UUID) -> Bool,
        hasLocalAudiobook: (UUID) -> Bool
    ) -> Decision {
        let action = message["action"] as? String ?? ""
        guard isPlayCommand(action: action, currentlyPlaying: currentlyPlaying) else { return .skip(.notAPlayCommand) }
        guard isRemoteMode else { return .skip(.notRemoteMode) }
        if intent == false { return .skip(.userNoLongerWantsPlay) }
        if let tappedAt = message["timestamp"] as? Double, now - tappedAt > maxTapAge {
            return .skip(.tapTooOld)
        }
        guard let item = item(
            contentID: message["contentId"] as? String,
            contentType: message["contentType"] as? String
        ) ?? fallbackItem else { return .skip(.noItem) }
        switch item {
        case .episode(let id): return hasLocalEpisode(id) ? .startLocally(item) : .skip(.noLocalFile)
        case .audiobook(let id): return hasLocalAudiobook(id) ? .startLocally(item) : .skip(.noLocalFile)
        }
    }
}
