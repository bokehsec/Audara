import Foundation

/// Decides where a locally stored podcast episode should start playing on the Watch.
///
/// Two sources know a position for an episode:
/// - the Watch itself (`episode_position_<id>` + `episode_position_updated_<id>` in UserDefaults), and
/// - the iPhone, which sends its Continue Listening and On Deck lists with a position and (when
///   known) a `positionUpdatedAt` per entry. Those lists are stored on the Watch as
///   `iphone_continue_listening` / `iphone_on_deck`.
///
/// Rule (newer wins, never reset to 0 because of a phone entry):
/// - The phone candidate is the newest entry for the id across both lists (by `positionUpdatedAt`;
///   undated entries lose to dated ones). A candidate with position <= 0 is ignored.
/// - Both sides dated: phone wins when `phoneUpdatedAt >= watchUpdatedAt` (a tie goes to the phone).
/// - Only the phone is dated: phone wins (the Watch value is undated legacy data).
/// - Only the Watch is dated: Watch wins (an undated phone entry cannot prove it is newer).
/// - Neither is dated: the larger position wins.
///
/// The timestamps come from two different clocks (phone and Watch). They are assumed to be roughly
/// in sync, which holds for devices paired to the same iPhone.
enum WatchEpisodePositionResolver {
    enum Source: String {
        case phone
        case watch
        /// Neither side knows a position; start from the beginning.
        case none
    }

    struct PhonePosition: Equatable {
        let position: Double
        /// Seconds since 1970; 0 when the phone entry carried no timestamp.
        let updatedAt: Double
    }

    struct Resolution: Equatable {
        let position: Double
        let source: Source
        let watchPosition: Double
        let watchUpdatedAt: Double
        let phonePosition: Double?
        let phoneUpdatedAt: Double?

        /// One log-friendly line (no titles): which side won and both timestamps.
        func summary(episodeId: UUID) -> String {
            func ts(_ value: Double?) -> String {
                guard let value, value > 0 else { return "none" }
                return String(Int(value))
            }
            let phonePos = phonePosition.map { String(Int($0)) } ?? "none"
            return "episode=\(episodeId.uuidString.prefix(8)) start=\(Int(position))s source=\(source.rawValue) " +
                "watch=\(Int(watchPosition))s@\(ts(watchUpdatedAt)) phone=\(phonePos)s@\(ts(phoneUpdatedAt))"
        }
    }

    // MARK: - Pure resolution

    static func resolve(
        watchPosition: Double,
        watchUpdatedAt: Double,
        phone: PhonePosition?
    ) -> Resolution {
        let watchPos = max(0, watchPosition)
        let watchTs = max(0, watchUpdatedAt)

        func result(_ position: Double, _ source: Source) -> Resolution {
            Resolution(
                position: position,
                source: position > 0 ? source : .none,
                watchPosition: watchPos,
                watchUpdatedAt: watchTs,
                phonePosition: phone?.position,
                phoneUpdatedAt: phone?.updatedAt
            )
        }

        guard let phone, phone.position > 0 else {
            return result(watchPos, .watch)
        }
        let phoneTs = max(0, phone.updatedAt)

        let phoneWins: Bool
        switch (phoneTs > 0, watchTs > 0) {
        case (true, true): phoneWins = phoneTs >= watchTs
        case (true, false): phoneWins = true
        case (false, true): phoneWins = false
        case (false, false): phoneWins = phone.position > watchPos
        }
        return phoneWins ? result(phone.position, .phone) : result(watchPos, .watch)
    }

    // MARK: - Phone list lookup

    /// Newest phone entry for the episode across the given lists (pass Continue Listening and On Deck
    /// entries together). Undated entries (no `positionUpdatedAt`) lose to dated ones; among equals the
    /// first entry wins.
    static func newestPhonePosition(for episodeId: UUID, in entries: [[String: Any]]) -> PhonePosition? {
        let idString = episodeId.uuidString
        var best: PhonePosition?
        for entry in entries {
            guard (entry["id"] as? String) == idString else { continue }
            if let type = entry["contentType"] as? String, type != "podcastEpisode" { continue }
            let position = entry["position"] as? Double ?? 0
            let updatedAt = entry["positionUpdatedAt"] as? Double ?? 0
            let candidate = PhonePosition(position: position, updatedAt: updatedAt)
            if let current = best {
                if candidate.updatedAt > current.updatedAt { best = candidate }
            } else {
                best = candidate
            }
        }
        return best
    }

    // MARK: - UserDefaults wrapper

    static func positionKey(_ episodeId: UUID) -> String { "episode_position_\(episodeId.uuidString)" }
    static func updatedAtKey(_ episodeId: UUID) -> String { "episode_position_updated_\(episodeId.uuidString)" }

    static func resolveStored(
        for episodeId: UUID,
        phoneEntries: [[String: Any]],
        defaults: UserDefaults = .standard
    ) -> Resolution {
        resolve(
            watchPosition: defaults.double(forKey: positionKey(episodeId)),
            watchUpdatedAt: defaults.double(forKey: updatedAtKey(episodeId)),
            phone: newestPhonePosition(for: episodeId, in: phoneEntries)
        )
    }

    /// Resolves and, when the phone wins, writes its position and timestamp to the Watch's keys so the
    /// player (which reads them on load) starts from there. The Watch's own value is never overwritten
    /// when it wins.
    @discardableResult
    static func resolveAndPersist(
        for episodeId: UUID,
        phoneEntries: [[String: Any]],
        defaults: UserDefaults = .standard
    ) -> Resolution {
        let resolution = resolveStored(for: episodeId, phoneEntries: phoneEntries, defaults: defaults)
        if resolution.source == .phone {
            defaults.set(resolution.position, forKey: positionKey(episodeId))
            // An undated phone entry carries no authoring time; stamp it "now" so the stored pair is
            // well-formed and later Watch/phone comparisons have a timestamp to work with.
            let stamp = (resolution.phoneUpdatedAt ?? 0) > 0
                ? resolution.phoneUpdatedAt!
                : Date().timeIntervalSince1970
            defaults.set(stamp, forKey: updatedAtKey(episodeId))
        }
        return resolution
    }

    // MARK: - Audiobooks

    /// Newest phone Continue Listening entry for an audiobook (`contentType == "audiobook"`).
    static func newestPhoneAudiobookPosition(for audiobookId: UUID, in entries: [[String: Any]]) -> PhonePosition? {
        let idString = audiobookId.uuidString
        var best: PhonePosition?
        for entry in entries {
            guard (entry["id"] as? String) == idString,
                  (entry["contentType"] as? String) == "audiobook" else { continue }
            let candidate = PhonePosition(
                position: entry["position"] as? Double ?? 0,
                updatedAt: entry["positionUpdatedAt"] as? Double ?? 0
            )
            if best == nil || candidate.updatedAt > best!.updatedAt { best = candidate }
        }
        return best
    }

    /// Same newer-wins rule for an audiobook (`position_<id>` / `position_updated_<id>`). When the
    /// phone wins its position and timestamp are written to the Watch's keys.
    @discardableResult
    static func resolveAndPersistAudiobook(
        for audiobookId: UUID,
        phoneEntries: [[String: Any]],
        defaults: UserDefaults = .standard
    ) -> Resolution {
        let positionKey = "position_\(audiobookId.uuidString)"
        let updatedAtKey = "position_updated_\(audiobookId.uuidString)"
        let resolution = resolve(
            watchPosition: defaults.double(forKey: positionKey),
            watchUpdatedAt: defaults.double(forKey: updatedAtKey),
            phone: newestPhoneAudiobookPosition(for: audiobookId, in: phoneEntries)
        )
        if resolution.source == .phone {
            defaults.set(resolution.position, forKey: positionKey)
            let stamp = (resolution.phoneUpdatedAt ?? 0) > 0
                ? resolution.phoneUpdatedAt!
                : Date().timeIntervalSince1970
            defaults.set(stamp, forKey: updatedAtKey)
        }
        return resolution
    }
}
