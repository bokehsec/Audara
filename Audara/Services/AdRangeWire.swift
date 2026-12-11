//
//  AdRangeWire.swift
//  Audara
//
//  How ad ranges travel from the iPhone to the Watch (PP-3). Compiled into both targets.
//
//  - With an episode transfer: `adRanges` (flat `[start, end, start, end, ...]` seconds) in the
//    file metadata, plus `adRangesAt` (the phone's clock when the ranges were read). The ranges
//    key is left out when the episode has none.
//  - After the transfer: one `adRangesUpdate` userInfo message holding every episode on (or on its
//    way to) the Watch that has ranges. It replaces any undelivered earlier one, so a withdrawn
//    episode is simply absent from the newest message.
//
//  Older Watch builds ignore both; a new Watch with an older phone just gets no ranges.
//

import Foundation

enum AdRangeWire {
    static let updateAction = "adRangesUpdate"
    static let metadataRangesKey = "adRanges"
    static let metadataStampKey = "adRangesAt"

    /// Flat `[start, end, ...]` form of the ranges.
    static func encode(_ ranges: [AdRange]) -> [Double] {
        ranges.flatMap { [$0.start, $0.end] }
    }

    /// Ranges from a received flat array. Anything malformed (wrong type, odd count, non-numbers,
    /// non-finite, reversed) is dropped; the rest is normalised the same way the phone does.
    static func decode(_ value: Any?) -> [AdRange] {
        guard let array = value as? [Any] else { return [] }
        var numbers: [Double] = []
        numbers.reserveCapacity(array.count)
        for element in array {
            guard let number = (element as? NSNumber)?.doubleValue ?? (element as? Double), number.isFinite else { return [] }
            numbers.append(number)
        }
        guard numbers.count % 2 == 0 else { return [] }
        var ranges: [AdRange] = []
        var index = 0
        while index < numbers.count {
            let start = max(0, numbers[index]), end = max(0, numbers[index + 1])
            if end > start { ranges.append(AdRange(start: start, end: end)) }
            index += 2
        }
        return AdSegmentNormalizer.normalize(ranges)
    }

    /// Transfer metadata entries for an episode (empty when there are no ranges and no stamp).
    static func transferMetadata(ranges: [AdRange], stamp: Double) -> [String: Any] {
        var metadata: [String: Any] = [metadataStampKey: stamp]
        if !ranges.isEmpty { metadata[metadataRangesKey] = encode(ranges) }
        return metadata
    }

    /// The `adRangesUpdate` message for the given episodes (only those with ranges).
    static func updateMessage(entries: [UUID: [AdRange]], timestamp: Double) -> [String: Any] {
        let list: [[String: Any]] = entries
            .filter { !$0.value.isEmpty }
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map { ["id": $0.key.uuidString, "r": encode($0.value)] }
        return ["action": updateAction, "timestamp": timestamp, "episodes": list]
    }

    struct Update: Equatable {
        var timestamp: Double
        var entries: [UUID: [AdRange]]
    }

    /// The content of an `adRangesUpdate` message, or nil when it has no usable timestamp.
    /// Bad entries are skipped; a message with no good entries means "no episode has ranges".
    static func decodeUpdate(_ message: [String: Any]) -> Update? {
        guard let timestamp = (message["timestamp"] as? NSNumber)?.doubleValue, timestamp > 0 else { return nil }
        var entries: [UUID: [AdRange]] = [:]
        for item in message["episodes"] as? [[String: Any]] ?? [] {
            guard let idString = item["id"] as? String, let id = UUID(uuidString: idString) else { continue }
            let ranges = decode(item["r"])
            if !ranges.isEmpty { entries[id] = ranges }
        }
        return Update(timestamp: timestamp, entries: entries)
    }
}
