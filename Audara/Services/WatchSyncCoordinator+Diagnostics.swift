import Foundation
import WatchConnectivity
@preconcurrency import CoreData

// MARK: - Orphaned Outstanding Transfer Scavenging

extension WatchSyncCoordinator {

    /// Reverse reconciliation: scan WCSession outstanding transfers and cancel any
    /// that have no matching DB record in an active transfer state.
    ///
    /// The forward check (DB → WCSession) already exists in checkForStuckSegmentTransfers() etc.
    /// This is the missing reverse check (WCSession → DB).
    ///
    /// An outstanding transfer is considered orphaned if:
    /// - Its parsed metadata yields no identifiable entity, OR
    /// - The identified entity's sync state is not in an active transfer state, OR
    /// - The identified entity no longer exists in Core Data
    @discardableResult
    func cancelOrphanedOutstandingTransfers(reason: String) -> Int {
        guard let session else { return 0 }

        let outstandingTransfers = session.outstandingFileTransfers
        guard !outstandingTransfers.isEmpty else { return 0 }

        let context = PersistenceController.shared.viewContext
        var cancelledCount = 0

        for transfer in outstandingTransfers {
            let metadata = transfer.file.metadata ?? [:]
            let parsed = parseTransferIdentity(from: metadata)

            let hasMatchingActiveRecord: Bool

            switch parsed.kind {
            case .segment:
                hasMatchingActiveRecord = hasActiveSegmentRecord(segmentId: parsed.segmentId, context: context)
            case .episode:
                hasMatchingActiveRecord = hasActiveEpisodeRecord(episodeId: parsed.episodeId, context: context)
            case .audiobook:
                hasMatchingActiveRecord = hasActiveAudiobookRecord(audiobookId: parsed.audiobookId, context: context)
            case .unknown:
                hasMatchingActiveRecord = false
            }

            if !hasMatchingActiveRecord {
                let identityDesc = parsed.identityKey ?? transfer.file.fileURL.lastPathComponent
                logSync.warning("🧹 SCAVENGE [\(reason)]: Cancelling orphaned outstanding transfer: kind=\(String(describing: parsed.kind)) identity=\(identityDesc)")
                transfer.cancel()

                if let transferUUID = parsed.transferUUID {
                    cleanupTransfer(transferId: transferUUID)
                }
                cancelledCount += 1
            }
        }

        return cancelledCount
    }

    /// Check if a segment has an active (queued/transferring/awaitingConfirmation) sync state in the DB.
    func hasActiveSegmentRecord(segmentId: UUID?, context: NSManagedObjectContext) -> Bool {
        guard let segmentId else { return false }
        let request = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        request.predicate = NSPredicate(
            format: "id == %@ AND watchSyncState.state IN %@",
            segmentId as CVarArg,
            ["queued", "transferring", "awaitingConfirmation"]
        )
        request.fetchLimit = 1
        return (try? context.count(for: request)) ?? 0 > 0
    }

    /// Check if an episode has an active (queued/transferring/awaitingConfirmation) sync state in the DB.
    func hasActiveEpisodeRecord(episodeId: UUID?, context: NSManagedObjectContext) -> Bool {
        guard let episodeId else { return false }
        let request = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        request.predicate = NSPredicate(
            format: "episode.id == %@ AND state IN %@",
            episodeId as CVarArg,
            ["queued", "transferring", "awaitingConfirmation"]
        )
        request.fetchLimit = 1
        return (try? context.count(for: request)) ?? 0 > 0
    }

    /// Check if an audiobook has an active (queued/transferring/awaitingConfirmation) sync state in the DB.
    func hasActiveAudiobookRecord(audiobookId: UUID?, context: NSManagedObjectContext) -> Bool {
        guard let audiobookId else { return false }
        let request = NSFetchRequest<NSManagedObject>(entityName: "WatchSyncState")
        request.predicate = NSPredicate(
            format: "audiobook.id == %@ AND state IN %@",
            audiobookId as CVarArg,
            ["queued", "transferring", "awaitingConfirmation"]
        )
        request.fetchLimit = 1
        return (try? context.count(for: request)) ?? 0 > 0
    }

}

// MARK: - Integration Extensions

extension WatchSyncCoordinator {

    /// Check if an audiobook should sync to Watch
    func shouldSync(audiobook: Audiobook) -> Bool {
        return audiobook.watchSyncState?.value(forKey: "shouldSync") as? Bool ?? false
    }

    /// Check if an audiobook is currently on the Watch
    func isOnWatch(audiobook: Audiobook) -> Bool {
        return audiobook.watchSyncState?.value(forKey: "onWatch") as? Bool ?? false
    }

    /// Get current sync state for an audiobook
    func syncState(for audiobook: Audiobook) -> String {
        return audiobook.watchSyncState?.value(forKey: "state") as? String ?? "idle"
    }

    /// Get sync progress for an audiobook
    func syncProgress(for audiobook: Audiobook) -> Double {
        return audiobook.watchSyncState?.value(forKey: "progress") as? Double ?? 0.0
    }

    /// Get comprehensive sync health and performance metrics
    func getSyncHealthMetrics() -> [String: Any] {
        var metrics: [String: Any] = [:]

        // Operation timings
        metrics["averageTransferTime"] = operationMetrics["fileTransfer"] ?? 0
        metrics["averageSecuritySetupTime"] = operationMetrics["securitySetup"] ?? 0

        // Current state
        let load = effectiveTransferLoad()
        metrics["activeTransfers"] = load.activeUnionCount
        metrics["activeTransfersLocal"] = load.localCount
        metrics["activeTransfersOutstanding"] = load.outstandingCount
        metrics["activeSecurityScopes"] = activeSecurityScopedURLs.count
        metrics["watchAvailableStorageBytes"] = watchAvailableStorageBytes as Any
        metrics["watchStorageUpdatedAt"] = watchStorageUpdatedAt as Any
        metrics["backpressureActive"] = isWatchStorageBackpressureActive()
        metrics["segmentCircuitBreaker"] = isSegmentCircuitBreakerTripped
        metrics["episodeCircuitBreaker"] = isEpisodeCircuitBreakerTripped
        metrics["segmentFailureCount"] = segmentFailureCount
        metrics["episodeFailureCount"] = episodeFailureCount

        // Session health
        if let session = session {
            metrics["sessionActivated"] = session.activationState == .activated
            metrics["watchReachable"] = session.isReachable
            metrics["outstandingTransfers"] = session.outstandingFileTransfers.count
        }

        return metrics
    }

    func resumeSegmentLaneAfterCircuitBreaker() {
        resetSegmentFailureCircuitBreaker(reason: "manualResume")
        requestTransferPump(reason: "resumeSegmentLane")
    }

    func resumeEpisodeLaneAfterCircuitBreaker() {
        resetEpisodeFailureCircuitBreaker(reason: "manualResume")
        requestTransferPump(reason: "resumeEpisodeLane")
    }

    func registerSecurityScopedResourceForTesting(audiobookId: UUID, url: URL, hasAccess: Bool) {
        activeSecurityScopedURLs[audiobookId] = (url: url, hasAccess: hasAccess)
    }

    func securityScopedResourceCountForTesting() -> Int {
        activeSecurityScopedURLs.count
    }

    func cleanupSecurityScopedResourceForTesting(audiobookId: UUID) {
        cleanupSecurityScopedResource(for: audiobookId)
    }

    func deletePhoneSideSegmentFilesForTesting(for audiobook: Audiobook, context: NSManagedObjectContext) {
        deletePhoneSideSegmentFiles(for: audiobook, context: context)
    }

    @discardableResult
    func normalizeLegacyAwaitingConfirmationStatesForTesting(context: NSManagedObjectContext) -> Int {
        normalizeLegacyAwaitingConfirmationStates(context: context)
    }

    @discardableResult
    func retryWatchAppInstallErrorsForTesting(context: NSManagedObjectContext) -> Int {
        retryWatchAppInstallErrors(context: context)
    }

    @discardableResult
    func shouldSendSegmentManifestForTesting(audiobookId: UUID, fingerprint: String) -> Bool {
        shouldSendSegmentManifest(audiobookId: audiobookId, fingerprint: fingerprint)
    }

    func clearSegmentManifestFingerprintForTesting(audiobookId: UUID) {
        clearSegmentManifestFingerprint(for: audiobookId)
    }

    func syncAudiobookStateFromSegmentsForTesting(_ audiobook: Audiobook) {
        syncAudiobookStateFromSegments(audiobook)
    }

    func beginSegmentationRepairLeaseForTesting(audiobookId: UUID, allowStaleRecovery: Bool = false) throws {
        _ = try acquireSegmentationRepairLease(for: audiobookId, allowStaleRecovery: allowStaleRecovery)
    }

    func endSegmentationRepairLeaseForTesting(audiobookId: UUID) {
        releaseSegmentationRepairLease(SegmentationRepairLease(audiobookId: audiobookId))
    }

    func hasSegmentationRepairLeaseForTesting(audiobookId: UUID) -> Bool {
        segmentationRepairInFlight.contains(audiobookId) && hasSegmentationRepairMarker(for: audiobookId)
    }
}
