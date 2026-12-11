import Foundation
import CoreData
import WatchConnectivity
import os

private let logSpeed = Logger(subsystem: "com.audara.app", category: "playback-speed")

/// Keeps per-audiobook and per-show playback speed in step between iPhone and Watch.
///
/// Each side sends its whole speed map as one queued userInfo transfer (replacing any
/// still-undelivered one). For each book or show, the most recent change wins.
/// Keys match the Watch: `audiobook:<uuid>` and `podcast:<uuid>`.
@MainActor
enum PlaybackSpeedSync {
    static let action = "playbackSpeeds"
    static let timestampsDefaultsKey = "playback_speed_updated_at_v1"

    static func key(for playable: Playable?) -> String? {
        switch playable {
        case let audiobook as Audiobook: return audiobook.id.map { "audiobook:\($0.uuidString)" }
        case let episode as Episode: return episode.podcast?.id.map { "podcast:\($0.uuidString)" }
        default: return nil
        }
    }

    /// Stamp a speed the user just chose on the phone and share it with the Watch.
    static func recordLocalChange(for playable: Playable?, defaults: UserDefaults = .standard) {
        guard let key = key(for: playable) else { return }
        var stamps = timestamps(defaults)
        stamps[key] = Date().timeIntervalSince1970
        defaults.set(stamps, forKey: timestampsDefaultsKey)
        sendToWatch()
    }

    /// Store any Watch speeds newer than ours. Returns the keys whose speed was adopted.
    @discardableResult
    static func applyFromWatch(
        _ entries: [[String: Any]],
        context: NSManagedObjectContext = PersistenceController.shared.viewContext,
        defaults: UserDefaults = .standard
    ) -> Set<String> {
        var stamps = timestamps(defaults)
        var adopted = Set<String>()
        for entry in entries {
            guard let key = entry["key"] as? String,
                  let rate = (entry["rate"] as? NSNumber)?.doubleValue, rate.isFinite, rate > 0,
                  let updatedAt = (entry["updatedAt"] as? NSNumber)?.doubleValue,
                  updatedAt > (stamps[key] ?? 0),
                  setStoredRate(min(max(rate, 0.5), 2.0), forKey: key, context: context) else { continue }
            stamps[key] = updatedAt
            adopted.insert(key)
        }
        guard !adopted.isEmpty else { return adopted }
        defaults.set(stamps, forKey: timestampsDefaultsKey)
        if context.hasChanges {
            do { try context.save() } catch { logSpeed.error("Failed to save Watch playback speeds: \(error.localizedDescription)") }
        }
        return adopted
    }

    /// Every book or show with a non-default or explicitly chosen speed.
    static func allEntries(
        context: NSManagedObjectContext = PersistenceController.shared.viewContext,
        defaults: UserDefaults = .standard
    ) -> [[String: Any]] {
        let stamps = timestamps(defaults)
        var entries: [[String: Any]] = []
        func add(_ key: String, _ rate: Double) {
            let updatedAt = stamps[key]
            guard rate != 1.0 || updatedAt != nil else { return }
            entries.append(["key": key, "rate": rate, "updatedAt": updatedAt ?? 0])
        }
        for book in (try? context.fetch(Audiobook.fetchRequest())) ?? [] {
            if let id = book.id { add("audiobook:\(id.uuidString)", book.customSpeed) }
        }
        for show in (try? context.fetch(Podcast.fetchRequest())) ?? [] {
            if let id = show.id { add("podcast:\(id.uuidString)", show.customSpeed) }
        }
        return entries
    }

    static func sendToWatch() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        let entries = allEntries()
        guard !entries.isEmpty else { return }
        for transfer in session.outstandingUserInfoTransfers where transfer.userInfo["action"] as? String == action {
            transfer.cancel()
        }
        session.transferUserInfo(["action": action, "speeds": entries])
    }

    private static func timestamps(_ defaults: UserDefaults) -> [String: Double] {
        defaults.dictionary(forKey: timestampsDefaultsKey) as? [String: Double] ?? [:]
    }

    private static func setStoredRate(_ rate: Double, forKey key: String, context: NSManagedObjectContext) -> Bool {
        let parts = key.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[1])) else { return false }
        switch parts[0] {
        case "audiobook":
            let request = Audiobook.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
            request.fetchLimit = 1
            guard let book = try? context.fetch(request).first else { return false }
            book.customSpeed = rate
        case "podcast":
            let request = Podcast.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
            request.fetchLimit = 1
            guard let show = try? context.fetch(request).first else { return false }
            show.customSpeed = rate
        default:
            return false
        }
        return true
    }
}
