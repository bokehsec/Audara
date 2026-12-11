import Foundation
import WatchConnectivity
@preconcurrency import CoreData

// MARK: - Watch Communication
//
// Outbound messaging helpers: manifest, progress, and queued/completed notifications
// sent from iPhone to Watch. All methods require an active WCSession.

extension WatchSyncCoordinator {

    func sendSegmentManifest(audiobookId: UUID, segments: [NSManagedObject]) async {
        guard let session = session else { return }

        var segmentInfo: [[String: Any]] = []
        segmentInfo.reserveCapacity(segments.count)
        for segment in segments {
            let segId: String = (segment.value(forKey: "id") as? UUID)?.uuidString ?? ""
            let segIndex: Int = Int(segment.value(forKey: "segmentIndex") as? Int32 ?? 0)
            let segTitle: String = segment.value(forKey: "title") as? String ?? ""
            let segDuration: Double = segment.value(forKey: "duration") as? Double ?? 0.0
            let segStart: Double = segment.value(forKey: "startTime") as? Double ?? 0.0
            let segChapter: Bool = segment.value(forKey: "isChapterBased") as? Bool ?? false
            let segSize: Int = Int(segment.value(forKey: "fileSize") as? Int64 ?? 0)
            var info: [String: Any] = [
                "id": segId,
                "index": segIndex,
                "title": segTitle,
                "duration": segDuration,
                "startTime": segStart,
                "isChapterBased": segChapter,
                "fileSize": segSize
            ]
            if let checksum = await checksumForSegmentFile(segment), !checksum.isEmpty {
                info["checksum"] = checksum
            }
            segmentInfo.append(info)
        }

        let message: [String: Any] = [
            "action": "segmentManifest",
            "audiobookId": audiobookId.uuidString,
            "segments": segmentInfo,
            "totalSegments": segments.count,
            "timestamp": Date().timeIntervalSince1970
        ]

        let fingerprint = segmentManifestFingerprint(for: segmentInfo)
        guard shouldSendSegmentManifest(audiobookId: audiobookId, fingerprint: fingerprint) else {
            logSync.info("📦 MANIFEST: Suppressed duplicate manifest for audiobook \(audiobookId)")
            return
        }

        if session.isReachable {
            // Prefer immediate delivery when reachable
            session.sendMessage(message, replyHandler: nil) { error in
                self.logSync.error("Failed to send segment manifest: \(error.localizedDescription)")
            }
            logSync.info("📦 MANIFEST: Sent segment manifest immediately (Watch reachable)")
        } else {
            // Fallback: Queue for background delivery when Watch becomes available
            session.transferUserInfo(message)
            logSync.info("📦 MANIFEST: Queued segment manifest for background delivery (Watch unreachable)")
        }
    }

    func segmentManifestFingerprint(for segmentInfo: [[String: Any]]) -> String {
        segmentInfo
            .map { segment in
                let id = segment["id"] as? String ?? ""
                let index = segment["index"] as? Int ?? 0
                let duration = segment["duration"] as? Double ?? 0.0
                let startTime = segment["startTime"] as? Double ?? 0.0
                let fileSize = segment["fileSize"] as? Int ?? 0
                let checksum = segment["checksum"] as? String ?? ""
                return "\(id)|\(index)|\(duration)|\(startTime)|\(fileSize)|\(checksum)"
            }
            .sorted()
            .joined(separator: "#")
    }

    @discardableResult
    func shouldSendSegmentManifest(audiobookId: UUID, fingerprint: String) -> Bool {
        if segmentManifestFingerprints[audiobookId] == fingerprint {
            return false
        }
        segmentManifestFingerprints[audiobookId] = fingerprint
        return true
    }

    func clearSegmentManifestFingerprint(for audiobookId: UUID?) {
        guard let audiobookId else { return }
        segmentManifestFingerprints.removeValue(forKey: audiobookId)
    }

    /// Computes (or returns a cached) SHA256 for a segment's on-disk file. Hashing runs off the
    /// main actor via `ChecksumCache` and is cached per (path, size, mtime), so a segment is
    /// hashed once per generation rather than on every enqueue/manifest-send/reconcile (H2).
    func checksumForSegmentFile(_ segment: NSManagedObject) async -> String? {
        if let relativePath = segment.value(forKey: "fileRelativePath") as? String,
           !relativePath.isEmpty,
           let url = StorageService.shared.resolveSegmentPath(relativePath) {
            return await ChecksumCache.shared.sha256Hex(of: url)
        }

        if let url = segment.value(forKey: "fileURL") as? URL,
           FileManager.default.fileExists(atPath: url.path) {
            return await ChecksumCache.shared.sha256Hex(of: url)
        }

        return nil
    }

    func sendTransferQueuedMessage(audiobookId: UUID, title: String? = nil) {
        guard let session = session else { return }
        var message: [String: Any] = [
            "action": "transferQueued",
            "audiobookId": audiobookId.uuidString,
            "timestamp": Date().timeIntervalSince1970
        ]
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            message["title"] = title
        }
        if session.isReachable {
            session.sendMessage(message, replyHandler: nil) { error in
                self.logSync.debug("Failed to send transferQueued: \(error.localizedDescription)")
            }
        } else {
            session.transferUserInfo(message)
            logSync.debug("📲 transferQueued queued via transferUserInfo (Watch not reachable)")
        }
    }

    func sendSegmentProgressMessage(
        audiobookId: UUID?,
        segmentId: UUID,
        progress: Double,
        bookProgress: Double? = nil,
        segmentIndex: Int? = nil,
        completedSegments: Int? = nil,
        totalSegments: Int? = nil
    ) {
        guard let session = session,
              let audiobookId = audiobookId else { return }

        var message: [String: Any] = [
            "action": "transferProgress",
            "audiobookId": audiobookId.uuidString,
            "segmentId": segmentId.uuidString,
            "progress": progress,
            "timestamp": Date().timeIntervalSince1970
        ]
        if let bookProgress {
            message["bookProgress"] = bookProgress
        }
        if let segmentIndex {
            message["segmentIndex"] = segmentIndex
        }
        if let completedSegments {
            message["completedSegments"] = completedSegments
        }
        if let totalSegments {
            message["totalSegments"] = totalSegments
        }

        if session.isReachable {
            session.sendMessage(message, replyHandler: nil) { error in
                self.logSync.debug("Failed to send segment progress: \(error.localizedDescription)")
            }
        } else {
            session.transferUserInfo(message)
            logSync.debug("📲 segmentProgress queued via transferUserInfo (Watch not reachable)")
        }
    }

    func sendTransferCompletedMessage(audiobookId: UUID) {
        guard let session = session else { return }

        let message: [String: Any] = [
            "action": "transferCompleted",
            "audiobookId": audiobookId.uuidString,
            "timestamp": Date().timeIntervalSince1970
        ]

        if session.isReachable {
            session.sendMessage(message, replyHandler: nil) { error in
                self.logSync.error("Failed to send transferCompleted message: \(error.localizedDescription)")
            }
        } else {
            session.transferUserInfo(message)
            logSync.debug("📲 transferCompleted queued via transferUserInfo (Watch not reachable)")
        }
    }

    func sendEpisodeTransferQueuedMessage(
        episodeId: UUID,
        podcastId: UUID,
        title: String,
        podcastTitle: String,
        artworkData: Data?
    ) {
        guard let session = session else { return }
        var message: [String: Any] = [
            "action": "episodeTransferQueued",
            "episodeId": episodeId.uuidString,
            "podcastId": podcastId.uuidString,
            "title": title,
            "podcastTitle": podcastTitle,
            "timestamp": Date().timeIntervalSince1970
        ]
        if let artworkData {
            message["artworkData"] = artworkData
        }
        if session.isReachable {
            session.sendMessage(message, replyHandler: nil) { error in
                self.logSync.debug("Failed to send episodeTransferQueued: \(error.localizedDescription)")
            }
        } else {
            session.transferUserInfo(message)
            logSync.debug("📲 episodeTransferQueued queued via transferUserInfo (Watch not reachable)")
        }
    }

    func sendEpisodeProgressMessage(episodeId: UUID, progress: Double) {
        guard let session = session else { return }
        let message: [String: Any] = [
            "action": "episodeTransferProgress",
            "episodeId": episodeId.uuidString,
            "progress": progress,
            "timestamp": Date().timeIntervalSince1970
        ]
        if session.isReachable {
            session.sendMessage(message, replyHandler: nil) { _ in }
        } else {
            session.transferUserInfo(message)
            logSync.debug("📲 episodeProgress queued via transferUserInfo (Watch not reachable)")
        }
    }

}
