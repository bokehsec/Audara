import SwiftUI
import WatchConnectivity
import WatchKit

struct WatchPhonePlaylistsView: View {
    @EnvironmentObject var viewModel: WatchViewModel
    @EnvironmentObject var router: WatchRouter

    @State private var isLoading = false
    @State private var loadError: String?
    @State private var activeRequestID: UUID?
    @State private var requestTimeoutWorkItem: DispatchWorkItem?

    private let requestTimeout: TimeInterval = 8

    private var playlists: [WatchPlaylistSummary] { viewModel.playlists }

    var body: some View {
        Group {
            if let msg = phoneUnavailableMessage, playlists.isEmpty {
                unavailableView(message: msg)
            } else if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Loading…")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loadError, playlists.isEmpty {
                unavailableView(message: loadError)
            } else if playlists.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "music.note.list")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("No playlists synced")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Enable Watch sync on a playlist in Audara on iPhone.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
            } else {
                List(playlists) { playlist in
                    NavigationLink(value: WatchRoute.phonePlaylistDetail(id: playlist.id)) {
                        PlaylistRow(playlist: playlist)
                    }
                }
            }
        }
        .navigationTitle("Playlists")
        .onAppear { requestPlaylists() }
        .onDisappear { cancelPendingRequest() }
    }

    // MARK: - Network

    private var phoneUnavailableMessage: String? {
        viewModel.interactivePhoneRequestAvailabilityMessage()
    }

    private func requestPlaylists() {
        if let msg = phoneUnavailableMessage {
            loadError = msg
            isLoading = false
            return
        }

        let requestID = UUID()
        activeRequestID = requestID
        isLoading = true
        loadError = nil
        scheduleTimeout(for: requestID)

        WCSession.default.sendMessage(
            ["action": "requestPlaylists"],
            replyHandler: { reply in
                DispatchQueue.main.async {
                    guard completeRequest(requestID) else { return }
                    if let raw = reply["playlists"] as? [[String: Any]] {
                        viewModel.storePlaylists(raw)
                    }
                    isLoading = false
                }
            },
            errorHandler: { error in
                DispatchQueue.main.async {
                    guard completeRequest(requestID) else { return }
                    loadError = "iPhone not reachable. Open Audara on your iPhone and try again."
                    isLoading = false
                }
            }
        )
    }

    private func scheduleTimeout(for requestID: UUID) {
        requestTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem {
            guard activeRequestID == requestID, isLoading else { return }
            activeRequestID = nil
            requestTimeoutWorkItem = nil
            loadError = "iPhone not reachable. Open Audara on your iPhone and try again."
            isLoading = false
        }
        requestTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + requestTimeout, execute: work)
    }

    private func completeRequest(_ requestID: UUID) -> Bool {
        guard activeRequestID == requestID else { return false }
        requestTimeoutWorkItem?.cancel()
        requestTimeoutWorkItem = nil
        activeRequestID = nil
        return true
    }

    private func cancelPendingRequest() {
        requestTimeoutWorkItem?.cancel()
        requestTimeoutWorkItem = nil
        activeRequestID = nil
    }

    // MARK: - Helpers

    @ViewBuilder
    private func unavailableView(message: String) -> some View {
        WatchPhoneRecoveryView(viewModel: viewModel, message: message, onRetry: requestPlaylists)
    }


}

// MARK: - Detail View

struct WatchPhonePlaylistDetailView: View {
    @EnvironmentObject var viewModel: WatchViewModel
    @EnvironmentObject var router: WatchRouter

    let playlistId: UUID
    @State private var markedPlayedItemIds: Set<UUID> = []

    private var playlist: WatchPlaylistSummary? {
        viewModel.playlists.first { $0.id == playlistId }
    }

    var body: some View {
        Group {
            if let playlist {
                if playlist.items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "music.note.list")
                            .font(.title2)
                            .foregroundColor(.secondary)
                        Text("No items in this playlist")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding()
                } else {
                    List(playlist.items) { item in
                        Button(action: { play(item) }) {
                            PlaylistItemRow(item: item)
                        }
                        .buttonStyle(.plain)
                        .watchMarkedPlayedRow(isMarkedPlayed: markedPlayedItemIds.contains(item.id))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            WatchMarkPlayedButton {
                                markPlayed(item)
                            }
                            .disabled(item.kind != .episode || markedPlayedItemIds.contains(item.id))

                            WatchRemoveButton {
                                removeFromQueue(item)
                            }
                            .disabled(item.kind != .episode || markedPlayedItemIds.contains(item.id))
                        }
                    }
                }
            } else {
                Text("Playlist not found")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle(playlist?.title ?? "Playlist")
    }

    private func play(_ item: WatchPlaylistItem) {
        guard item.kind == .episode, let episodeId = item.episodeId else {
            Log.audio("⌚ Tap did not start playback: playlist item is not an episode (list=phonePlaylist)")
            return
        }
        guard !markedPlayedItemIds.contains(item.id) else {
            Log.audio("⌚ Tap did not start playback: episode \(episodeId.uuidString.prefix(8)) already marked played (list=phonePlaylist)")
            return
        }
        WKInterfaceDevice.current().play(.click)
        let message: [String: Any] = [
            "action": "play",
            "contentId": episodeId.uuidString,
            "contentType": "podcastEpisode",
            "contentTitle": item.title,
            "timestamp": Date().timeIntervalSince1970
        ]
        viewModel.registerManualModeSelection(.remote)
        viewModel.sendMessage(message)
        viewModel.setMode(.remote)
        router.showPlayer()
    }

    private func markPlayed(_ item: WatchPlaylistItem) {
        guard item.kind == .episode, let episodeId = item.episodeId else { return }
        WKInterfaceDevice.current().play(.success)
        markedPlayedItemIds.insert(item.id)
        viewModel.sendMarkPlayedRequest(
            contentID: episodeId,
            contentType: "podcastEpisode",
            allowBackgroundDelivery: false
        ) { success in
            guard success else {
                markedPlayedItemIds.remove(item.id)
                WKInterfaceDevice.current().play(.failure)
                return
            }
        }
    }

    private func removeFromQueue(_ item: WatchPlaylistItem) {
        guard item.kind == .episode, let episodeId = item.episodeId else { return }
        WKInterfaceDevice.current().play(.success)
        markedPlayedItemIds.insert(item.id)
        viewModel.sendRemoveFromQueueRequest(
            contentID: episodeId,
            contentType: "podcastEpisode",
            allowBackgroundDelivery: false
        ) { success in
            guard success else {
                markedPlayedItemIds.remove(item.id)
                WKInterfaceDevice.current().play(.failure)
                return
            }
        }
    }
}

// MARK: - Rows

private struct PlaylistRow: View {
    let playlist: WatchPlaylistSummary

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "music.note.list")
                .font(.body)
                .foregroundColor(.accentColor)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.title)
                    .font(.body)
                    .lineLimit(2)
                Text("\(playlist.items.count) item\(playlist.items.count == 1 ? "" : "s")")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }
}

struct PlaylistItemRow: View {
    let item: WatchPlaylistItem
    var artworkDataOverride: Data? = nil

    var body: some View {
        HStack(spacing: 8) {
            if let data = artworkDataOverride ?? item.artworkData, let uiImage = UIImage(data: data) {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .cornerRadius(4)
                    .clipped()
            } else {
                Image(systemName: "mic")
                    .font(.body)
                    .frame(width: 36, height: 36)
                    .background(Color.secondary.opacity(0.2))
                    .cornerRadius(4)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.body)
                    .lineLimit(2)
                if !item.podcastTitle.isEmpty {
                    Text(item.podcastTitle)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}
