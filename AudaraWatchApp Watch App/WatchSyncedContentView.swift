import SwiftUI
import WatchKit
import Combine

enum WatchSyncedContentAlert: Identifiable {
    case deleteAudiobook(LocalItem)
    case cannotDelete

    var id: String {
        switch self {
        case .deleteAudiobook(let item): return "deleteAudiobook_\(item.id.uuidString)"
        case .cannotDelete: return "cannotDelete"
        }
    }
}

struct WatchAudiobooksView: View {
    @Environment(\.appAccent) private var appAccent
    @ObservedObject var viewModel: WatchViewModel
    var onSelected: (() -> Void)? = nil

    @State private var audiobooks: [LocalItem] = []
    @State private var activeAlert: WatchSyncedContentAlert?
    @State private var syncStatusCancellable: AnyCancellable?
    @State private var markedPlayedItemIds: Set<String> = []

    private var isEmpty: Bool {
        audiobooks.isEmpty
    }

    var body: some View {
        Group {
            if isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "applewatch.slash")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("No audiobooks on this Watch")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Sync audiobooks from Manage Downloads.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
            } else {
                List {
                    Section("Audiobooks") {
                        ForEach(audiobooks) { item in
                            Button(action: { selectAudiobook(item) }) {
                                HStack(spacing: 8) {
                                    if let data = item.artwork, let uiImage = UIImage(data: data) {
                                        Image(uiImage: uiImage)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                            .frame(width: 36, height: 36)
                                            .cornerRadius(4)
                                            .clipped()
                                    } else {
                                        Image(systemName: "book.closed")
                                            .font(.body)
                                            .frame(width: 36, height: 36)
                                            .background(Color.secondary.opacity(0.2))
                                            .cornerRadius(4)
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title)
                                            .font(.body)
                                            .lineLimit(2)
                                        HStack {
                                            if let author = item.author, !author.isEmpty {
                                                Text(author)
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                            }
                                            Spacer()
                                            if item.duration > 0 || item.position > 0 {
                                                Text(item.formattedElapsed)
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                            }
                                        }

                                        if let syncLabel = audiobookSyncLabel(for: item) {
                                            HStack(spacing: 4) {
                                                Image(systemName: syncLabel.icon)
                                                    .font(.system(size: 10, weight: .medium))
                                                    .foregroundColor(syncLabel.color)
                                                    .frame(width: 12)
                                                Text(syncLabel.text)
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundColor(syncLabel.color)
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(!item.hasPlayableLocalAudio)
                            .opacity(item.hasPlayableLocalAudio ? 1.0 : 0.55)
                            .accessibilityHint(accessibilityHint(for: item))
                            .watchMarkedPlayedRow(isMarkedPlayed: markedPlayedItemIds.contains("audiobook_\(item.id.uuidString)"))
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                WatchMarkPlayedButton {
                                    markAudiobookPlayed(item)
                                }
                                .disabled(markedPlayedItemIds.contains("audiobook_\(item.id.uuidString)"))

                                Button(role: .destructive) {
                                    WKInterfaceDevice.current().play(.click)
                                    activeAlert = .deleteAudiobook(item)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Audiobooks")
        .onAppear {
            reload()
            setupObservers()
        }
        .onDisappear {
            syncStatusCancellable?.cancel()
        }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .deleteAudiobook(let localItem):
                return Alert(
                    title: Text("Delete Audiobook"),
                    message: Text("Remove '\(localItem.title)' from Watch?"),
                    primaryButton: .destructive(Text("Delete")) {
                        deleteAudiobook(localItem)
                    },
                    secondaryButton: .cancel()
                )
            case .cannotDelete:
                return Alert(
                    title: Text("Cannot Delete"),
                    message: Text("This audiobook is currently playing. Stop playback before deleting."),
                    dismissButton: .default(Text("OK"))
                )
            }
        }
    }

    private func setupObservers() {
        syncStatusCancellable = NotificationCenter.default
            .publisher(for: .watchSyncStatusChanged)
            .merge(with: NotificationCenter.default.publisher(for: .watchFileReceived))
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { _ in reload() }
    }

    private func reload() {
        audiobooks = viewModel.loadLocalItems()
    }

    private struct AudiobookSyncLabel {
        let text: String
        let icon: String
        let color: Color
    }

    private func audiobookSyncLabel(for item: LocalItem) -> AudiobookSyncLabel? {
        switch item.syncStatus {
        case .synced, .notSynced:
            return nil
        case .syncing(let progress):
            return AudiobookSyncLabel(
                text: "\(Int(progress * 100))% synced",
                icon: "arrow.triangle.2.circlepath",
                color: appAccent
            )
        case .queued:
            return AudiobookSyncLabel(
                text: "Queued",
                icon: "clock.circle",
                color: .orange
            )
        case .partial:
            let text = segmentSyncPercent(for: item).map { "\($0)% synced" } ?? "Syncing"
            return AudiobookSyncLabel(
                text: text,
                icon: "arrow.triangle.2.circlepath",
                color: appAccent
            )
        case .error:
            return AudiobookSyncLabel(
                text: "Sync issue",
                icon: "exclamationmark.triangle.fill",
                color: .red
            )
        }
    }

    private func segmentSyncPercent(for item: LocalItem) -> Int? {
        guard !item.segmentStatuses.isEmpty else { return nil }
        let total = item.segmentStatuses.count
        let synced = item.segmentStatuses.filter { $0.status == .synced }.count
        guard synced < total else { return nil }
        return Int((Double(synced) / Double(total)) * 100)
    }

    private func accessibilityHint(for item: LocalItem) -> String {
        if !item.hasPlayableLocalAudio {
            return "Audio is still syncing"
        }
        if item.syncStatus == .partial {
            return "Some sections are not yet synced."
        }
        return ""
    }

    private func selectAudiobook(_ item: LocalItem) {
        guard item.hasPlayableLocalAudio else { return }
        guard !markedPlayedItemIds.contains("audiobook_\(item.id.uuidString)") else { return }
        if viewModel.playLocal(id: item.id) {
            onSelected?()
        }
    }

    private func deleteAudiobook(_ item: LocalItem) {
        if let currentBook = viewModel.currentAudiobook, currentBook.id == item.id {
            WKInterfaceDevice.current().play(.failure)
            activeAlert = .cannotDelete
            return
        }

        WKInterfaceDevice.current().play(.success)
        audiobooks.removeAll { $0.id == item.id }
        viewModel.deleteLocalAudiobook(id: item.id)
    }

    private func markAudiobookPlayed(_ item: LocalItem) {
        WKInterfaceDevice.current().play(.success)
        markedPlayedItemIds.insert("audiobook_\(item.id.uuidString)")
        viewModel.markLocalAudiobookPlayed(id: item.id)
    }
}
