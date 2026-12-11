import Foundation
import CryptoKit
import WatchConnectivity

enum WatchIngestFailureReason {
    static let insufficientStorage = "insufficientStorage"
    static let insufficientStorageErrorCode = 105
    static let insufficientStorageMessage = "Not enough watch storage. Free space, then sync this audiobook again from iPhone."
}

struct WatchIngestResult {
    let audiobookId: UUID?
    let episodeId: UUID?
    let podcastId: UUID?
    let isSegment: Bool
    let isEpisode: Bool
    let segmentIndex: Int?
    let finalURL: URL
    let finalSize: Int64
    let checksum: String?
    let segmentId: String?
    let expectedChecksum: String?

    /// Convenience initializer for audiobook results (preserves existing call sites)
    init(audiobookId: UUID, isSegment: Bool, segmentIndex: Int?, finalURL: URL, finalSize: Int64, checksum: String?, segmentId: String? = nil, expectedChecksum: String? = nil) {
        self.audiobookId = audiobookId
        self.episodeId = nil
        self.podcastId = nil
        self.isSegment = isSegment
        self.isEpisode = false
        self.segmentIndex = segmentIndex
        self.finalURL = finalURL
        self.finalSize = finalSize
        self.checksum = checksum
        self.segmentId = segmentId
        self.expectedChecksum = expectedChecksum
    }

    /// Full initializer for episode results
    init(audiobookId: UUID?, episodeId: UUID?, podcastId: UUID?, isSegment: Bool, isEpisode: Bool, segmentIndex: Int?, finalURL: URL, finalSize: Int64, checksum: String?, segmentId: String? = nil, expectedChecksum: String? = nil) {
        self.audiobookId = audiobookId
        self.episodeId = episodeId
        self.podcastId = podcastId
        self.isSegment = isSegment
        self.isEpisode = isEpisode
        self.segmentIndex = segmentIndex
        self.finalURL = finalURL
        self.finalSize = finalSize
        self.checksum = checksum
        self.segmentId = segmentId
        self.expectedChecksum = expectedChecksum
    }
}

final class WatchFileIngestor {
    static let shared = WatchFileIngestor()

    // Dedicated serial queue for all ingest work
    private let queue = DispatchQueue(label: "com.audara.watch.ingest", qos: .utility)

    // Opt-in checksum for integrity verification (off by default for performance)
    private let checksumEnabled: Bool = {
        ProcessInfo.processInfo.environment["WATCH_INGEST_CHECKSUM"] == "1"
    }()

    private init() {}

    /// Perform synchronous ingest of a received WCSessionFile on a background queue.
    /// Returns only after the file has been moved/copied into the app container (or throws).
    func ingest(file: WCSessionFile) throws -> WatchIngestResult {
        return try queue.sync {
            let metadata = file.metadata ?? [:]

            // Route episode files to dedicated handler
            let isEpisode = metadata["isEpisode"] as? Bool ?? false
            if isEpisode {
                return try ingestEpisode(file: file, metadata: metadata)
            }

            guard let idString = metadata["audiobookId"] as? String, let audiobookId = UUID(uuidString: idString) else {
                throw NSError(domain: "WatchIngest", code: 100, userInfo: [NSLocalizedDescriptionKey: "Missing or invalid audiobookId in file metadata"])
            }

            let isSegment = metadata["isSegment"] as? Bool ?? false
            let expectedSize = (metadata["fileSize"] as? NSNumber)?.int64Value
            let expectedChecksum = metadata["checksum"] as? String
            let segmentId = metadata["segmentId"] as? String
            let segmentIndexAny = metadata["segmentIndex"]
            let segmentIndex: Int? = {
                if let n = segmentIndexAny as? NSNumber { return n.intValue }
                if let i = segmentIndexAny as? Int { return i }
                if let i32 = segmentIndexAny as? Int32 { return Int(i32) }
                return nil
            }()

            // Audiobooks should never evict existing watch audio automatically.
            if let sizeNeeded = expectedSize, !WatchStorageManager.shared.canStoreFile(size: sizeNeeded) {
                throw NSError(
                    domain: "WatchIngest",
                    code: WatchIngestFailureReason.insufficientStorageErrorCode,
                    userInfo: [
                        NSLocalizedDescriptionKey: WatchIngestFailureReason.insufficientStorageMessage,
                        "failureReason": WatchIngestFailureReason.insufficientStorage
                    ]
                )
            }

            let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let destinationURL: URL = {
                if isSegment, let idx = segmentIndex {
                    return documentsURL.appendingPathComponent("\(audiobookId.uuidString)_segment_\(idx).m4a")
                } else {
                    return documentsURL.appendingPathComponent("\(audiobookId.uuidString).m4a")
                }
            }()

            // Remove existing file if present
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try? FileManager.default.removeItem(at: destinationURL)
            }

            // Move, fallback to copy
            do {
                try FileManager.default.moveItem(at: file.fileURL, to: destinationURL)
            } catch {
                try FileManager.default.copyItem(at: file.fileURL, to: destinationURL)
            }

            // Verify persistence and get size
            guard FileManager.default.fileExists(atPath: destinationURL.path) else {
                throw NSError(domain: "WatchIngest", code: 101, userInfo: [NSLocalizedDescriptionKey: "File missing after save"])
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
            let finalSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

            if let expected = expectedSize, expected > 0, finalSize != expected {
                try? FileManager.default.removeItem(at: destinationURL)
                throw NSError(domain: "WatchIngest", code: 102, userInfo: [NSLocalizedDescriptionKey: "Size mismatch: saved=\(finalSize) expected=\(expected)"])
            }

            var checksum: String? = nil
            if checksumEnabled, let expected = expectedChecksum, !expected.isEmpty {
                if let computed = sha256Hex(of: destinationURL) {
                    checksum = computed
                    if computed.lowercased() != expected.lowercased() {
                        try? FileManager.default.removeItem(at: destinationURL)
                        throw NSError(domain: "WatchIngest", code: 103, userInfo: [NSLocalizedDescriptionKey: "Checksum mismatch"])
                    }
                } else {
                    throw NSError(domain: "WatchIngest", code: 104, userInfo: [NSLocalizedDescriptionKey: "Failed to compute checksum"])
                }
            }

            // Update storage cache with the new file
            WatchStorageManager.shared.notifyFileReceived(at: destinationURL, size: finalSize)
            // Only record a checksum as identity if it was actually verified — recording the
            // unverified expected value here would claim a guarantee that was never checked.
            // Consumers (segmentIdentityCheck, phone-side inventory reconciliation) already
            // treat an absent checksum as a size-only match rather than a mismatch.
            WatchStorageManager.shared.recordFileIdentity(
                filename: destinationURL.lastPathComponent,
                segmentId: segmentId,
                checksum: checksum
            )
            
            return WatchIngestResult(audiobookId: audiobookId,
                                     isSegment: isSegment,
                                     segmentIndex: segmentIndex,
                                     finalURL: destinationURL,
                                     finalSize: finalSize,
                                     checksum: checksum,
                                     segmentId: segmentId,
                                     expectedChecksum: expectedChecksum)
        }
    }

    private func ingestEpisode(file: WCSessionFile, metadata: [String: Any]) throws -> WatchIngestResult {
        guard let episodeIdString = metadata["episodeId"] as? String,
              let episodeId = UUID(uuidString: episodeIdString),
              let podcastIdString = metadata["podcastId"] as? String,
              let podcastId = UUID(uuidString: podcastIdString) else {
            throw NSError(domain: "WatchIngest", code: 100, userInfo: [NSLocalizedDescriptionKey: "Missing episode or podcast ID in metadata"])
        }

        let expectedSize = (metadata["fileSize"] as? NSNumber)?.int64Value
        let expectedChecksum = metadata["checksum"] as? String

        // Determine file extension from source file
        let sourceExt = file.fileURL.pathExtension.isEmpty ? "mp3" : file.fileURL.pathExtension
        let destinationFilename = "episode_\(episodeId.uuidString).\(sourceExt)"
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let destinationURL = documentsURL.appendingPathComponent(destinationFilename)

        // Pre-cleanup to make room; if the budget still can't fit the file afterward, refuse
        // (matches the audiobook path below) rather than writing past the configured budget.
        if let sizeNeeded = expectedSize, !WatchStorageManager.shared.canStoreFile(size: sizeNeeded) {
            let evicted = WatchStorageManager.shared.cleanupOldFiles()
            if !evicted.isEmpty {
                NotificationCenter.default.post(name: .watchFilesEvicted, object: nil, userInfo: ["evicted": evicted])
            }
            if !WatchStorageManager.shared.canStoreFile(size: sizeNeeded) {
                throw NSError(
                    domain: "WatchIngest",
                    code: WatchIngestFailureReason.insufficientStorageErrorCode,
                    userInfo: [NSLocalizedDescriptionKey: WatchIngestFailureReason.insufficientStorageMessage]
                )
            }
        }

        // Remove existing file if present (re-sync)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }

        // Move file from temp location, fallback to copy
        do {
            try FileManager.default.moveItem(at: file.fileURL, to: destinationURL)
        } catch {
            try FileManager.default.copyItem(at: file.fileURL, to: destinationURL)
        }

        // Verify persistence and get size
        guard FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw NSError(domain: "WatchIngest", code: 101, userInfo: [NSLocalizedDescriptionKey: "Episode file missing after save"])
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
        let finalSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        if let expected = expectedSize, expected > 0, finalSize != expected {
            try? FileManager.default.removeItem(at: destinationURL)
            throw NSError(domain: "WatchIngest", code: 102, userInfo: [NSLocalizedDescriptionKey: "Episode size mismatch: saved=\(finalSize) expected=\(expected)"])
        }

        // Optional checksum verification
        var computedChecksum: String? = nil
        if checksumEnabled, let expected = expectedChecksum, !expected.isEmpty {
            if let computed = sha256Hex(of: destinationURL) {
                computedChecksum = computed
                if computed.lowercased() != expected.lowercased() {
                    try? FileManager.default.removeItem(at: destinationURL)
                    throw NSError(domain: "WatchIngest", code: 103, userInfo: [NSLocalizedDescriptionKey: "Episode checksum mismatch"])
                }
            } else {
                throw NSError(domain: "WatchIngest", code: 104, userInfo: [NSLocalizedDescriptionKey: "Failed to compute episode checksum"])
            }
        }

        // Update storage cache with the new file
        WatchStorageManager.shared.notifyFileReceived(at: destinationURL, size: finalSize)

        return WatchIngestResult(
            audiobookId: nil,
            episodeId: episodeId,
            podcastId: podcastId,
            isSegment: false,
            isEpisode: true,
            segmentIndex: nil,
            finalURL: destinationURL,
            finalSize: finalSize,
            checksum: computedChecksum
        )
    }

    private func sha256Hex(of url: URL) -> String? {
        guard let stream = InputStream(url: url) else { return nil }
        var hasher = SHA256()
        stream.open()
        defer { stream.close() }
        let bufferSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read < 0 { return nil }
            if read == 0 { break }
            hasher.update(data: Data(bytes: buffer, count: read))
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
