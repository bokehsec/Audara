//
//  AdSegmentNormalizer+PinePods.swift
//  Audara
//
//  The part of `AdSegmentNormalizer` that reads PinePods DTOs. iPhone only: the Watch gets
//  `AdSkipController.swift` without PinePods types.
//

import Foundation

extension AdSegmentNormalizer {
    /// Skippable ad ranges from the server's raw marks: `kind == "ad"` and status active or
    /// confirmed, sorted, clamped to >= 0, overlapping or touching ranges merged, short ones dropped.
    static func ranges(from segments: [PinePodsSkipSegment]) -> [AdRange] {
        let raw = segments.filter(\.isSkippableAd).compactMap { segment -> AdRange? in
            guard segment.startTime.isFinite, segment.endTime.isFinite else { return nil }
            let start = max(0, segment.startTime)
            let end = max(0, segment.endTime)
            return end > start ? AdRange(start: start, end: end) : nil
        }
        return normalize(raw)
    }
}
