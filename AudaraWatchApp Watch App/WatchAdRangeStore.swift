//
//  WatchAdRangeStore.swift
//  Audara Watch App
//
//  Ad ranges (PP-3) kept with the Watch's episode records, in the same `UserDefaults` that holds
//  `local_episode_meta_<id>`. One entry per episode: `episode_ad_ranges_<id>` =
//  `["r": [start, end, ...], "at": <phone clock when the phone read them>]`.
//
//  Ordering rules (the phone sends ranges with the transfer AND as later full-map updates, and
//  the two can arrive in either order):
//  - a full map at time T replaces everything older than T: listed episodes get its ranges,
//    unlisted ones are cleared, entries stamped after T are kept;
//  - transfer metadata stamped S applies only when S is not older than the entry it would replace
//    nor than the newest map seen (a map newer than S already said what this episode has).
//

import Foundation

struct WatchAdRangeStore {
    static let keyPrefix = "episode_ad_ranges_"
    static let watermarkKey = "watch_ad_ranges_map_at_v1"

    var defaults: UserDefaults = .standard

    private func key(_ id: UUID) -> String { Self.keyPrefix + id.uuidString }

    func ranges(for id: UUID) -> [AdRange] {
        guard let entry = defaults.dictionary(forKey: key(id)) else { return [] }
        return AdRangeWire.decode(entry["r"])
    }

    func stamp(for id: UUID) -> Double {
        (defaults.dictionary(forKey: key(id))?["at"] as? NSNumber)?.doubleValue ?? 0
    }

    var mapWatermark: Double { defaults.double(forKey: Self.watermarkKey) }

    /// Ids that currently have ranges stored.
    func storedIDs() -> [UUID] {
        defaults.dictionaryRepresentation().keys.compactMap { name in
            guard name.hasPrefix(Self.keyPrefix) else { return nil }
            return UUID(uuidString: String(name.dropFirst(Self.keyPrefix.count)))
        }
    }

    func remove(for id: UUID) {
        defaults.removeObject(forKey: key(id))
    }

    private func set(_ ranges: [AdRange], at stamp: Double, for id: UUID) {
        if ranges.isEmpty {
            defaults.removeObject(forKey: key(id))
        } else {
            defaults.set(["r": AdRangeWire.encode(ranges), "at": stamp], forKey: key(id))
        }
    }

    /// Ranges delivered with an episode file. Metadata from an older phone (no stamp) changes
    /// nothing. Returns true when the stored ranges changed.
    @discardableResult
    func applyTransferMetadata(_ metadata: [String: Any]?, episodeId: UUID) -> Bool {
        guard let stampValue = metadata?[AdRangeWire.metadataStampKey] as? NSNumber else { return false }
        let incoming = stampValue.doubleValue
        guard incoming > 0, incoming >= stamp(for: episodeId), incoming >= mapWatermark else { return false }
        let ranges = AdRangeWire.decode(metadata?[AdRangeWire.metadataRangesKey])
        let before = self.ranges(for: episodeId)
        set(ranges, at: incoming, for: episodeId)
        return before != ranges
    }

    /// A full `adRangesUpdate` map. Returns the episodes whose stored ranges changed.
    @discardableResult
    func apply(_ update: AdRangeWire.Update) -> Set<UUID> {
        guard update.timestamp >= mapWatermark else { return [] }
        var changed = Set<UUID>()
        for id in storedIDs() where update.entries[id] == nil && stamp(for: id) <= update.timestamp {
            remove(for: id)
            changed.insert(id)
        }
        for (id, ranges) in update.entries where stamp(for: id) <= update.timestamp {
            if self.ranges(for: id) != ranges { changed.insert(id) }
            set(ranges, at: update.timestamp, for: id)
        }
        defaults.set(update.timestamp, forKey: Self.watermarkKey)
        return changed
    }
}
