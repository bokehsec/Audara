import Foundation
import CoreData

// MARK: - Sendable Conformance
extension Audiobook: @unchecked Sendable {}

// MARK: - Convenience Properties for Segments
extension Audiobook {

    /// Returns true if this audiobook has segments (is sliced)
    var hasSegments: Bool {
        return (segments?.count ?? 0) > 0
    }

    /// Returns the number of segments
    var segmentCount: Int {
        return segments?.count ?? 0
    }

    /// Original imported files for multipart audiobooks, ordered on the audiobook timeline.
    var sortedSourceParts: [AudiobookSourcePart] {
        guard let parts = value(forKey: "sourceParts") as? NSSet else { return [] }
        return parts.compactMap { $0 as? AudiobookSourcePart }
            .sorted {
                if $0.partIndex == $1.partIndex {
                    return $0.startTime < $1.startTime
                }
                return $0.partIndex < $1.partIndex
            }
    }

    var hasSourceParts: Bool {
        !sortedSourceParts.isEmpty
    }

    var sourcePartCount: Int {
        sortedSourceParts.count
    }

    /// Chapters persisted at import (e.g. from a Storyteller server), ordered by start.
    /// Empty for ordinary imports, whose chapters are read from file metadata at playback.
    var storedChapters: [Chapter] {
        guard let set = value(forKey: "chapters") as? NSSet else { return [] }
        return set.compactMap { $0 as? Chapter }.sorted { $0.startTime < $1.startTime }
    }
}
