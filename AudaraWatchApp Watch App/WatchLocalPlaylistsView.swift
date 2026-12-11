import SwiftUI
import WatchKit

struct WatchLocalPlaylistsView: View {
    @EnvironmentObject var viewModel: WatchViewModel
    @EnvironmentObject var router: WatchRouter
    private let refreshTimer = Timer.publish(every: 300, on: .main, in: .common).autoconnect()

    private var localPlaylists: [WatchPlaylistSummary] {
        let localEpisodeIds = Set(viewModel.localEpisodes.map(\.id))
        return viewModel.playlists.filter { playlist in
            playlist.items.contains { item in
                guard item.kind == .episode, let episodeId = item.episodeId else { return false }
                return localEpisodeIds.contains(episodeId)
            }
        }
    }

    var body: some View {
        Group {
            if localPlaylists.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("No local playlists")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Episodes from synced playlists will appear here once downloaded to your Watch.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
            } else {
                List(localPlaylists) { playlist in
                    NavigationLink(value: WatchRoute.localPlaylistDetail(id: playlist.id)) {
                        LocalPlaylistRow(playlist: playlist, localEpisodeIds: Set(viewModel.localEpisodes.map(\.id)))
                    }
                }
            }
        }
        .navigationTitle("Local Playlists")
        .onAppear {
            viewModel.refreshPlaylistsFromPhoneIfAvailable(force: true, reason: "localPlaylistsAppear")
        }
        .onReceive(refreshTimer) { _ in
            viewModel.refreshPlaylistsFromPhoneIfAvailable(reason: "localPlaylistsPeriodic")
        }
    }
}

// MARK: - Detail View

struct WatchLocalPlaylistDetailView: View {
    @EnvironmentObject var viewModel: WatchViewModel
    @EnvironmentObject var router: WatchRouter

    let playlistId: UUID
    @State private var markedPlayedItemIds: Set<UUID> = []

    private var localEpisodeIds: Set<UUID> { Set(viewModel.localEpisodes.map(\.id)) }

    private var playlist: WatchPlaylistSummary? {
        viewModel.playlists.first { $0.id == playlistId }
    }

    private var localItems: [WatchPlaylistItem] {
        guard let playlist else { return [] }
        return playlist.items.filter { item in
            guard item.kind == .episode, let episodeId = item.episodeId else { return false }
            return localEpisodeIds.contains(episodeId)
        }
    }

    var body: some View {
        Group {
            if localItems.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("No local episodes in this playlist")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()
            } else {
                List(localItems) { item in
                    Button(action: { play(item) }) {
                        PlaylistItemRow(
                            item: item,
                            artworkDataOverride: localEpisode(for: item)?.artworkData
                        )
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
        }
        .navigationTitle(playlist?.title ?? "Playlist")
    }

    private func play(_ item: WatchPlaylistItem) {
        guard let episodeId = item.episodeId else {
            Log.audio("⌚ Tap did not start playback: playlist item has no episode id (list=localPlaylist)")
            return
        }
        let shortId = episodeId.uuidString.prefix(8)
        guard let episode = viewModel.localEpisodes.first(where: { $0.id == episodeId }) else {
            Log.error("⌚ Tap did not start playback: episode \(shortId) not in local episodes (list=localPlaylist)")
            viewModel.infoMessage = "Episode not found"
            viewModel.scheduleInfoClear()
            return
        }
        guard !markedPlayedItemIds.contains(item.id) else {
            Log.audio("⌚ Tap did not start playback: episode \(shortId) already marked played (list=localPlaylist)")
            return
        }
        WKInterfaceDevice.current().play(.click)
        _ = viewModel.playLocalEpisode(episode: episode, sourceList: "localPlaylist")
        router.showPlayer()
    }

    private func markPlayed(_ item: WatchPlaylistItem) {
        guard let episodeId = item.episodeId,
              let episode = viewModel.localEpisodes.first(where: { $0.id == episodeId }) else { return }
        WKInterfaceDevice.current().play(.success)
        markedPlayedItemIds.insert(item.id)
        viewModel.markLocalEpisodePlayed(episode)
    }

    private func removeFromQueue(_ item: WatchPlaylistItem) {
        guard let episodeId = item.episodeId,
              let episode = viewModel.localEpisodes.first(where: { $0.id == episodeId }) else { return }
        WKInterfaceDevice.current().play(.success)
        markedPlayedItemIds.insert(item.id)
        viewModel.archiveLocalEpisode(episode)
    }

    private func localEpisode(for item: WatchPlaylistItem) -> WatchEpisode? {
        guard let episodeId = item.episodeId else { return nil }
        return viewModel.localEpisodes.first { $0.id == episodeId }
    }
}

// MARK: - Row

private struct LocalPlaylistRow: View {
    let playlist: WatchPlaylistSummary
    let localEpisodeIds: Set<UUID>

    private var localCount: Int {
        playlist.items.filter { item in
            guard item.kind == .episode, let episodeId = item.episodeId else { return false }
            return localEpisodeIds.contains(episodeId)
        }.count
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.body)
                .foregroundColor(.green)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.title)
                    .font(.body)
                    .lineLimit(2)
                Text("\(localCount) ready")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }
}
