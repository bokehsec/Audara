import SwiftUI

struct EpisodeWatchSyncChip: View {
    @Environment(\.appAccent) private var appAccent
    @ObservedObject var syncState: EpisodeWatchSyncState
    var onReenableSync: ((UUID) -> Void)? = nil
    @State private var showingErrorSheet = false

    var body: some View {
        let state = syncState.state?.lowercased() ?? "idle"

        switch state {
        case "queued":
            chip(icon: "clock", text: "Queued for Watch", color: MartianTheme.textSecondary)
        case "transferring":
            HStack(spacing: 3) {
                ProgressView()
                    .scaleEffect(0.6)
                    .frame(width: 12, height: 12)
                Text("Sending to Watch · \(progressPercentage)%")
                    .font(.caption.weight(.medium))
                    .foregroundColor(appAccent)
            }
        case "awaitingconfirmation":
            chip(icon: "hourglass", text: "Confirming on Watch", color: appAccent)
        case "completed":
            chip(icon: "applewatch", text: syncState.onWatch ? "On Watch" : "Awaiting Watch confirmation", color: MartianTheme.textSecondary)
        case "error":
            Button {
                showingErrorSheet = true
            } label: {
                chip(icon: "exclamationmark.triangle.fill", text: "Watch transfer failed", color: .red)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Watch transfer failed. Show retry options")
            .sheet(isPresented: $showingErrorSheet) {
                SyncErrorSheet(
                    errorMessage: syncState.lastError,
                    errorCode: Int(syncState.lastErrorCode),
                    isRetryable: syncState.isSyncErrorRetryable,
                    onRetry: {
                        showingErrorSheet = false
                        if let episodeId = syncState.episode?.id {
                            WatchSyncCoordinator.shared.resetEpisodeSyncState(for: episodeId)
                        }
                    },
                    onStopSync: {
                        showingErrorSheet = false
                        if let episode = syncState.episode {
                            WatchSyncCoordinator.shared.cancelEpisodeTransfer(for: episode)
                        }
                    },
                    onDismiss: {
                        showingErrorSheet = false
                    }
                )
            }
        case "removed":
            Button {
                if let episodeId = syncState.episode?.id {
                    onReenableSync?(episodeId)
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.caption)
                    Text("Send to Watch again")
                        .font(.caption.weight(.medium))
                }
                .foregroundColor(appAccent)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        default:
            if syncState.shouldSync {
                chip(icon: "applewatch", text: "Ready to send to Watch", color: MartianTheme.textSecondary)
            }
        }
    }

    private var progressPercentage: Int {
        guard syncState.progress.isFinite else { return 0 }
        return Int(min(max(syncState.progress, 0), 1) * 100)
    }

    @ViewBuilder
    private func chip(icon: String, text: String?, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundColor(color)
            if let text = text {
                Text(text)
                    .font(.caption.weight(.medium))
                    .foregroundColor(color)
            }
        }
    }
}
