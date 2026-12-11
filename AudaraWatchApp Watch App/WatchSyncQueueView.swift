import SwiftUI
import WatchKit
import WatchConnectivity

struct WatchSyncQueueView: View {
    @Environment(\.appAccent) private var appAccent
    @EnvironmentObject var viewModel: WatchViewModel

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                // Header
                headerView

                // Queue content
                if viewModel.syncingBookIds.isEmpty && viewModel.syncingEpisodeIds.isEmpty {
                    emptyQueueView
                } else {
                    queueList
                }
            }
        }
        .background(Color.black)
        .navigationTitle("Sync Queue")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Subviews

    private var headerView: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle")
                    .font(.caption)
                    .foregroundColor(appAccent)

                if viewModel.syncingBookIds.isEmpty && viewModel.syncingEpisodeIds.isEmpty {
                    Text("Queue Empty")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                } else {
                    Text("Syncing \(syncingCount) of \(totalCount)")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.primary)
                }
            }

            if !viewModel.syncingBookIds.isEmpty || !viewModel.syncingEpisodeIds.isEmpty {
                Text("Transferring audio to Watch")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
    }

    private var emptyQueueView: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.largeTitle)
                .foregroundColor(.green)

            VStack(spacing: 4) {
                Text("All Synced!")
                    .font(.headline)
                    .foregroundColor(.primary)

                Text("No pending transfers")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private var queueList: some View {
        VStack(spacing: 8) {
            ForEach(queueEntries) { entry in
                SyncQueueItemView(
                    bookId: entry.id,
                    progress: entry.progress,
                    isActive: entry.isActive,
                    fallbackTitle: entry.fallbackTitle
                )
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 8)
    }

    private var syncingCount: Int {
        let activeBooks = viewModel.transferProgressByBook.filter { $0.value > 0 }.count
        let activeEpisodes = viewModel.transferProgressByEpisode.filter { $0.value > 0 }.count
        return activeBooks + activeEpisodes
    }

    private var totalCount: Int {
        viewModel.syncingBookIds.count + viewModel.syncingEpisodeIds.count
    }

    private var queueEntries: [SyncQueueEntry] {
        let books = viewModel.syncingBookIds.map { id in
            let progress = viewModel.transferProgressByBook[id] ?? 0
            return SyncQueueEntry(id: id, progress: progress, isActive: progress > 0,
                                  fallbackTitle: resolvedFallbackTitle(for: id, isEpisode: false))
        }
        let episodes = viewModel.syncingEpisodeIds.map { id in
            let progress = viewModel.transferProgressByEpisode[id] ?? 0
            return SyncQueueEntry(id: id, progress: progress, isActive: progress > 0,
                                  fallbackTitle: resolvedFallbackTitle(for: id, isEpisode: true))
        }
        return (books + episodes).sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive && !rhs.isActive }
            let titleOrder = lhs.fallbackTitle.localizedCaseInsensitiveCompare(rhs.fallbackTitle)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private func resolvedFallbackTitle(for id: UUID, isEpisode: Bool) -> String {
        let key = isEpisode ? "local_episode_meta_\(id.uuidString)" : "local_meta_\(id.uuidString)"
        if let meta = UserDefaults.standard.dictionary(forKey: key),
           let title = meta["title"] as? String,
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        return isEpisode ? "Episode \(id.uuidString.prefix(4))" : "Audiobook \(id.uuidString.prefix(4))"
    }
}

private struct SyncQueueEntry: Identifiable {
    let id: UUID
    let progress: Double
    let isActive: Bool
    let fallbackTitle: String
}

// MARK: - Supporting Views

struct SyncQueueItemView: View {
    @Environment(\.appAccent) private var appAccent
    let bookId: UUID
    let progress: Double
    let isActive: Bool
    let fallbackTitle: String

    @State private var bookTitle: String

    init(bookId: UUID, progress: Double, isActive: Bool, fallbackTitle: String) {
        self.bookId = bookId
        self.progress = progress
        self.isActive = isActive
        self.fallbackTitle = fallbackTitle
        _bookTitle = State(initialValue: fallbackTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                // Status indicator
                statusIndicator

                // Book info
                VStack(alignment: .leading, spacing: 2) {
                    Text(bookTitle)
                        .font(.caption.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(2)

                    statusLabel
                }

                Spacer()
            }

            // Progress bar
            if isActive {
                VStack(spacing: 4) {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(appAccent)

                    HStack {
                        Text("\(Int(progress * 100))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(appAccent)
                        Spacer()
                    }
                }
            }
        }
        .padding(10)
        .background(Color(.darkGray).opacity(0.3))
        .cornerRadius(8)
        .onAppear {
            requestBookTitle()
        }
    }

    private var statusIndicator: some View {
        ZStack {
            if isActive {
                Circle()
                    .stroke(appAccent.opacity(0.3), lineWidth: 2)
                    .frame(width: 24, height: 24)

                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(appAccent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: 24, height: 24)
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.3), value: progress)
            } else {
                Circle()
                    .fill(Color.orange.opacity(0.2))
                    .frame(width: 24, height: 24)

                Image(systemName: "clock")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
        }
    }

    private var statusLabel: some View {
        HStack(spacing: 4) {
            if isActive {
                Text("Syncing")
                    .foregroundColor(appAccent)
            } else {
                Text("Queued")
                    .foregroundColor(.orange)
            }
        }
        .font(.caption2.weight(.medium))
    }

    private func requestBookTitle() {
        // Request book title from iPhone
        let message: [String: Any] = [
            "action": "getBookTitle",
            "bookId": bookId.uuidString
        ]

        WCSession.default.sendMessage(message, replyHandler: { reply in
            DispatchQueue.main.async {
                if let title = reply["title"] as? String,
                   !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    bookTitle = title
                }
            }
        }) { error in
            #if DEBUG
            print("❌ Failed to get book title: \(error)")
            #endif
        }
    }
}

// MARK: - Statistics View

struct SyncStatsView: View {
    @Environment(\.appAccent) private var appAccent
    let activeCount: Int
    let queuedCount: Int

    var body: some View {
        HStack(spacing: 16) {
            StatItem(
                icon: "arrow.down.circle.fill",
                value: "\(activeCount)",
                label: "Active",
                color: appAccent
            )

            Divider()
                .frame(height: 30)

            StatItem(
                icon: "clock.fill",
                value: "\(queuedCount)",
                label: "Queued",
                color: .orange
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(.darkGray).opacity(0.3))
        .cornerRadius(10)
    }
}

struct StatItem: View {
    let icon: String
    let value: String
    let label: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundColor(color)

            VStack(alignment: .leading, spacing: 0) {
                Text(value)
                    .font(.headline.monospacedDigit())
                    .foregroundColor(.primary)

                Text(label)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

#Preview {
    NavigationStack {
        WatchSyncQueueView()
            .environmentObject(WatchViewModel())
    }
}
