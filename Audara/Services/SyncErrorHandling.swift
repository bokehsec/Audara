import Foundation

enum SyncErrorCategory: Equatable {
    case network
    case diskSpace
    case fileNotFound
    case localSourceMissing
    case corruption
    case sessionInactive
    case watchAppMissing
    case cancelled
    case timeout
    /// Episode file over `WatchSyncCoordinator.maxWatchEpisodeBytes`; never sent to the Watch.
    case fileTooLarge
    case unknown
}

struct SyncError: Equatable {
    let category: SyncErrorCategory
    let underlying: String
    let audiobookId: UUID?
    let episodeId: UUID?
    let timestamp: Date
    let errorCode: Int

    var isRetryable: Bool {
        switch category {
        case .diskSpace, .corruption:
            return false
        case .watchAppMissing:
            return false
        case .localSourceMissing, .fileTooLarge:
            return false
        case .network, .timeout, .fileNotFound, .sessionInactive, .cancelled, .unknown:
            return true
        }
    }

    var localizedDescription: String {
        underlying
    }

    /// User-facing copy for `lastError` surfaces (M3). Raw WCSession/Foundation
    /// localizedDescriptions are developer-speak; logs keep the raw `underlying`.
    var userMessage: String {
        switch category {
        case .network, .sessionInactive, .timeout:
            return "Connection to your Apple Watch was interrupted. Tap retry when your Watch is nearby."
        case .diskSpace:
            return "Not enough storage on your Apple Watch. Free up space, then sync again."
        case .fileNotFound, .localSourceMissing:
            return "This audio file isn't available locally on your iPhone. Download or re-import it, then try syncing again."
        case .corruption:
            return "This file couldn't be transferred correctly. Tap retry to sync it again."
        case .watchAppMissing:
            return "Install the Audara app on your Apple Watch, then try syncing again."
        case .fileTooLarge:
            return WatchSyncCoordinator.WatchSyncUserMessage.episodeTooLarge
        case .cancelled, .unknown:
            return "Sync didn't finish. Tap retry to try again."
        }
    }

    static func from(nsError: NSError, audiobookId: UUID? = nil, episodeId: UUID? = nil) -> SyncError {
        let category: SyncErrorCategory
        let code = nsError.code

        switch code {
        case 7006:
            category = .watchAppMissing
        case 7014:
            category = .localSourceMissing
        case 100:
            category = .fileNotFound
        case 101:
            category = .fileNotFound
        case 102:
            category = .corruption
        case 103:
            category = .corruption
        case 104:
            category = .corruption
        case 105:
            category = .diskSpace
        default:
            if nsError.domain == "WatchIngest" {
                category = .unknown
            } else if nsError.domain == NSCocoaErrorDomain {
                category = .fileNotFound
            } else {
                category = .network
            }
        }

        return SyncError(
            category: category,
            underlying: nsError.localizedDescription,
            audiobookId: audiobookId,
            episodeId: episodeId,
            timestamp: Date(),
            errorCode: code
        )
    }

    static func fromMessage(_ message: String, code: Int, audiobookId: UUID? = nil, episodeId: UUID? = nil) -> SyncError {
        let category: SyncErrorCategory

        switch code {
        case 7006:
            category = .watchAppMissing
        case 7014:
            category = .localSourceMissing
        case WatchSyncCoordinator.episodeTooLargeErrorCode:
            category = .fileTooLarge
        case 100:
            category = .fileNotFound
        case 101:
            category = .fileNotFound
        case 102:
            category = .corruption
        case 103:
            category = .corruption
        case 104:
            category = .corruption
        case 105:
            category = .diskSpace
        default:
            category = .unknown
        }

        return SyncError(
            category: category,
            underlying: message,
            audiobookId: audiobookId,
            episodeId: episodeId,
            timestamp: Date(),
            errorCode: code
        )
    }
}

extension SyncError {
    static let insufficientStorage = SyncError(
        category: .diskSpace,
        underlying: "Not enough watch storage. Free space, then sync this audiobook again from iPhone.",
        audiobookId: nil,
        episodeId: nil,
        timestamp: Date(),
        errorCode: 105
    )
}
