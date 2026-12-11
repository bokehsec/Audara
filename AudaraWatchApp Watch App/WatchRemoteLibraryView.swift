import SwiftUI
import WatchKit
import WatchConnectivity

struct WatchRemoteLibraryView: View {
    @Environment(\.appAccent) private var appAccent
    @EnvironmentObject var viewModel: WatchViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var isLoading = true
    @State private var remoteBooks: [RemoteAudiobook] = []
    @State private var filterOption: LibraryFilter = .all
    @State private var loadError: String?

    enum LibraryFilter: String, CaseIterable {
        case all = "All"
        case synced = "On Watch"
        case syncing = "Syncing"
        case notSynced = "Not Synced"
    }

    var body: some View {
        Group {
            if let loadError, remoteBooks.isEmpty {
                WatchPhoneRecoveryView(viewModel: viewModel, message: loadError, onRetry: requestLibraryFromiPhone)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        // Header
                        headerView

                        // Filter picker
                        filterPicker

                        if let loadError {
                            errorCard(message: loadError)
                        }

                        // Library content
                        if isLoading {
                            loadingView
                        } else if filteredBooks.isEmpty && loadError == nil {
                            emptyStateView
                        } else if !filteredBooks.isEmpty {
                            libraryList
                        }
                    }
                }
            }
        }
        .background(Color.black)
        .navigationTitle("iPhone Audiobooks")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            requestLibraryFromiPhone()
        }
    }

    // MARK: - Subviews

    private var headerView: some View {
        VStack(spacing: 4) {
            HStack {
                Image(systemName: "iphone")
                    .font(.caption)
                    .foregroundColor(appAccent)
                Text("iPhone Audiobooks")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.primary)
            }

            if !remoteBooks.isEmpty {
                Text("\(remoteBooks.count) audiobook\(remoteBooks.count == 1 ? "" : "s")")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 8)
    }

    private var filterPicker: some View {
        Picker("Filter", selection: $filterOption) {
            ForEach(LibraryFilter.allCases, id: \.self) { option in
                Text(option.rawValue).tag(option)
            }
        }
        .pickerStyle(.navigationLink)
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Loading library...")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }

    private func errorCard(message: String) -> some View {
        WatchPhoneRecoveryView(viewModel: viewModel, message: message, onRetry: requestLibraryFromiPhone, scrolls: false)
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: filterOption == .all ? "books.vertical" : "line.3.horizontal.decrease.circle")
                .font(.title)
                .foregroundColor(.secondary)

            Text(emptyStateMessage)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            if filterOption != .all {
                Button("Show All") {
                    filterOption = .all
                }
                .font(.caption.weight(.medium))
                .foregroundColor(appAccent)
            }
        }
        .padding()
        .frame(maxWidth: .infinity)
        .padding(.top, 20)
    }

    private var emptyStateMessage: String {
        switch filterOption {
        case .all:
            return "No audiobooks on iPhone.\nImport audiobooks to get started."
        case .synced:
            return "No audiobooks synced to Watch yet.\nEnable sync on audiobooks from the list below."
        case .syncing:
            return "No audiobooks currently syncing."
        case .notSynced:
            return "All audiobooks are synced!"
        }
    }

    private var libraryList: some View {
        VStack(spacing: 6) {
            ForEach(filteredBooks) { book in
                RemoteAudiobookRow(
                    book: book,
                    onToggleSync: {
                        toggleSync(for: book)
                    }
                )
            }
        }
        .padding(.horizontal, 4)
    }

    private var filteredBooks: [RemoteAudiobook] {
        switch filterOption {
        case .all:
            return remoteBooks
        case .synced:
            return remoteBooks.filter { $0.syncState == .completed }
        case .syncing:
            return remoteBooks.filter { $0.syncState == .syncing || $0.syncState == .queued }
        case .notSynced:
            return remoteBooks.filter { $0.syncState == .idle || $0.syncState == .error }
        }
    }

    // MARK: - Actions

    private func requestLibraryFromiPhone() {
        isLoading = true
        loadError = nil

        // Send message to iPhone requesting library
        WCSession.default.sendMessage(
            ["action": "requestLibrary"],
            replyHandler: { reply in
                DispatchQueue.main.async {
                    parseLibraryReply(reply)
                    isLoading = false
                }
            },
            errorHandler: { error in
                DispatchQueue.main.async {
                    #if DEBUG
                    print("❌ Failed to request library: \(error)")
                    #endif
                    loadError = "iPhone not reachable. Open Audara on iPhone."
                    isLoading = false
                }
            }
        )
    }

    private func parseLibraryReply(_ reply: [String: Any]) {
        guard let booksData = reply["audiobooks"] as? [[String: Any]] else {
            #if DEBUG
            print("❌ Invalid library response format")
            #endif
            loadError = "Could not load library. Try again."
            return
        }

        remoteBooks = booksData.compactMap { bookData in
            guard let idString = bookData["id"] as? String,
                  let id = UUID(uuidString: idString),
                  let title = bookData["title"] as? String else {
                return nil
            }

            let author = bookData["author"] as? String
            let duration = bookData["duration"] as? TimeInterval ?? 0
            let shouldSync = bookData["shouldSync"] as? Bool ?? false
            let stateString = bookData["syncState"] as? String ?? "idle"
            let progress = bookData["syncProgress"] as? Double ?? 0.0

            let syncState: RemoteSyncState
            switch stateString.lowercased() {
            case "completed":
                syncState = .completed
            case "transferring":
                syncState = .syncing
            case "queued":
                syncState = .queued
            case "error":
                syncState = .error
            default:
                syncState = .idle
            }

            return RemoteAudiobook(
                id: id,
                title: title,
                author: author,
                duration: duration,
                shouldSync: shouldSync,
                syncState: syncState,
                syncProgress: progress
            )
        }

        #if DEBUG
        print("📚 Received \(remoteBooks.count) audiobooks from iPhone")
        #endif
        loadError = nil
    }

    private func toggleSync(for book: RemoteAudiobook) {
        // Send toggle message to iPhone
        let message: [String: Any] = [
            "action": "toggleSync",
            "audiobookId": book.id.uuidString,
            "shouldSync": !book.shouldSync
        ]

        WCSession.default.sendMessage(message, replyHandler: nil) { error in
            #if DEBUG
            print("❌ Failed to toggle sync: \(error)")
            #endif
        }

        // Optimistically update local state
        if let index = remoteBooks.firstIndex(where: { $0.id == book.id }) {
            remoteBooks[index].shouldSync = !book.shouldSync
            if remoteBooks[index].shouldSync {
                remoteBooks[index].syncState = .queued
            }
        }
    }
}

// MARK: - Supporting Views

struct RemoteAudiobookRow: View {
    @Environment(\.appAccent) private var appAccent
    var book: RemoteAudiobook
    let onToggleSync: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                // Sync status icon
                syncStatusIcon

                // Book info
                VStack(alignment: .leading, spacing: 2) {
                    Text(book.title)
                        .font(.caption.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(2)

                    if let author = book.author {
                        Text(author)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    HStack(spacing: 4) {
                        Text(formatDuration(book.duration))
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        if book.syncState != .idle {
                            Text("•")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            syncStatusText
                        }
                    }
                }

                Spacer()

                // Sync toggle button
                Button {
                    WKInterfaceDevice.current().play(.click)
                    onToggleSync()
                } label: {
                    Image(systemName: book.shouldSync ? "checkmark.circle.fill" : "plus.circle")
                        .font(.title3)
                        .foregroundColor(toggleIconColor)
                }
                .buttonStyle(.plain)
            }

            // Progress bar for syncing books
            if book.syncState == .syncing {
                ProgressView(value: book.syncProgress)
                    .progressViewStyle(.linear)
                    .tint(appAccent)
            }
        }
        .padding(10)
        .background(Color(.darkGray).opacity(0.3))
        .cornerRadius(8)
    }

    private var syncStatusIcon: some View {
        ZStack {
            Circle()
                .fill(statusColor.opacity(0.2))
                .frame(width: 28, height: 28)

            Image(systemName: statusIconName)
                .font(.caption)
                .foregroundColor(statusColor)
        }
    }

    private var syncStatusText: some View {
        Group {
            switch book.syncState {
            case .completed:
                Text("On Watch")
                    .foregroundColor(.green)
            case .syncing:
                Text("\(Int(book.syncProgress * 100))%")
                    .foregroundColor(appAccent)
            case .queued:
                Text("Queued")
                    .foregroundColor(.orange)
            case .error:
                Text("Error")
                    .foregroundColor(.red)
            case .idle:
                EmptyView()
            }
        }
        .font(.caption2.weight(.medium))
    }

    private var statusColor: Color {
        switch book.syncState {
        case .completed: return .green
        case .syncing: return appAccent
        case .queued: return .orange
        case .error: return .red
        case .idle: return .gray
        }
    }

    private var toggleIconColor: Color {
        switch book.syncState {
        case .completed:
            return .green
        case .queued:
            return .orange
        case .error:
            return .red
        case .syncing, .idle:
            return appAccent
        }
    }

    private var statusIconName: String {
        switch book.syncState {
        case .completed: return "checkmark.circle.fill"
        case .syncing: return "arrow.down.circle"
        case .queued: return "clock"
        case .error: return "exclamationmark.triangle"
        case .idle: return "applewatch"
        }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let hours = Int(duration) / 3600
        let minutes = Int(duration) / 60 % 60

        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }
}

// MARK: - Data Models

struct RemoteAudiobook: Identifiable {
    let id: UUID
    let title: String
    let author: String?
    let duration: TimeInterval
    var shouldSync: Bool
    var syncState: RemoteSyncState
    var syncProgress: Double
}

enum RemoteSyncState {
    case idle
    case queued
    case syncing
    case completed
    case error
}

#Preview {
    NavigationStack {
        WatchRemoteLibraryView()
            .environmentObject(WatchViewModel())
    }
}
