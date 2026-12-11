import Foundation
import CoreData
import SwiftUI
import WatchConnectivity

// MARK: - EpisodeWatchSyncState Computed Properties for UI

extension EpisodeWatchSyncState {

    var displayState: String {
        switch state?.lowercased() ?? "idle" {
        case "idle":
            return shouldSync ? "Ready" : "Not syncing"
        case "queued":
            return "Queued"
        case "transferring":
            return "\(Int(progress * 100))%"
        case "awaitingconfirmation":
            return "Finalizing"
        case "completed":
            return "Completed"
        case "error":
            return "Error"
        case "removed":
            return "Removed from Watch"
        default:
            return "Unknown"
        }
    }

    var detailedDisplayState: String {
        guard shouldSync else { return "Not syncing" }

        let isWatchReachable = WCSession.default.isReachable

        switch state?.lowercased() ?? "idle" {
        case "error":
            if lastErrorCode == 7006 {
                return "Install Audara on watch"
            }
            if lastErrorCode == 7014 {
                return "Audio file missing — re-import to sync"
            }
            if lastError?.contains("Watch") == true || lastErrorCode == 7013 {
                return lastErrorCode == 7013 ? "Download file on iPhone to sync" : "Open watch app to sync"
            }
            return "Sync Error - Tap to retry"
        case "completed":
            return "On Apple Watch"
        case "transferring":
            return "Syncing to Watch"
        case "queued":
            return isWatchReachable ? "Queued for sync" : "Waiting for watch connection"
        case "awaitingconfirmation":
            return "Finalizing on watch"
        case "removed":
            return "Removed - Tap to re-enable sync"
        default:
            return "Ready to sync"
        }
    }

    var progressPercentage: Int {
        return Int(progress * 100)
    }

    var iconName: String {
        switch state?.lowercased() ?? "idle" {
        case "error":
            return "exclamationmark.triangle.fill"
        case "completed":
            return "checkmark.circle.fill"
        case "transferring":
            return "arrow.down.circle.fill"
        case "queued":
            return "clock.fill"
        case "awaitingconfirmation":
            return "hourglass"
        case "removed":
            return "arrow.triangle.2.circlepath"
        default:
            return "applewatch"
        }
    }

    var displayColor: SyncStatusColor {
        switch state?.lowercased() ?? "idle" {
        case "queued":
            return .orange
        case "transferring", "awaitingconfirmation":
            return .blue
        case "completed":
            return .green
        case "error":
            return .red
        case "removed":
            return .orange
        default:
            return .secondary
        }
    }

    var swiftUIColor: Color {
        switch state?.lowercased() ?? "idle" {
        case "queued":
            return .orange
        case "transferring", "awaitingconfirmation":
            return .blue
        case "completed":
            return .green
        case "error":
            return .red
        case "removed":
            return .orange
        default:
            return .secondary
        }
    }

    var isActiveSync: Bool {
        return ["queued", "transferring"].contains(state?.lowercased() ?? "idle")
    }

    var hasError: Bool {
        return state?.lowercased() == "error"
    }

    var displayError: String? {
        guard hasError, let error = lastError else { return nil }
        return error
    }

    var isSyncErrorRetryable: Bool {
        guard hasError else { return true }
        let syncError = SyncError.fromMessage(lastError ?? "", code: Int(lastErrorCode))
        return syncError.isRetryable
    }
}

// MARK: - Episode Extension for Sync State

extension Episode {

    func getOrCreateWatchSyncState(in context: NSManagedObjectContext) -> EpisodeWatchSyncState? {
        if let existingState = watchSyncState {
            return existingState
        }

        guard let entity = NSEntityDescription.entity(forEntityName: "EpisodeWatchSyncState", in: context) else {
            return nil
        }

        let syncState = EpisodeWatchSyncState(entity: entity, insertInto: context)
        syncState.episode = self
        syncState.state = "idle"
        syncState.progress = 0.0
        syncState.shouldSync = false
        syncState.onWatch = false
        syncState.updatedAt = Date()

        self.watchSyncState = syncState

        return syncState
    }

    var episodeSyncState: EpisodeWatchSyncState? {
        return watchSyncState
    }

    var shouldSyncToWatch: Bool {
        get {
            return episodeSyncState?.shouldSync ?? false
        }
        set {
            guard let context = managedObjectContext else { return }

            let state = getOrCreateWatchSyncState(in: context)
            state?.shouldSync = newValue
            state?.updatedAt = Date()

            do {
                try context.save()
            } catch {
                #if DEBUG
                print("Failed to save episode shouldSyncToWatch change: \(error)")
                #endif
            }
        }
    }

    var syncDisplayState: String {
        return episodeSyncState?.displayState ?? "Not syncing"
    }

    var syncStatusColor: SyncStatusColor {
        return episodeSyncState?.displayColor ?? .secondary
    }
}
