// Episode details remain a reading surface above the mini-player while browsing.
import SwiftUI
import Combine

struct EpisodePreviewView: View {
    @ObservedObject var episode: Episode
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    let bottomClearance: CGFloat
    /// Optional host action retains a playlist's playback context.
    var onPlay: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil

    @Environment(\.appAccent) private var appAccent

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var notesFontSize: CGFloat = 17
    @State private var snapshot = EpisodePresentationSnapshot()
    @State private var parsedShowNotes: AttributedString?
    @State private var playlistViewModel: PlaylistViewModel?
    @State private var showAddToPlaylist = false

    static let cardHeightRatio: CGFloat = 0.76

    private var isCurrentEpisode: Bool {
        playerViewModel.currentPlayable?.playableId == snapshot.id
    }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                VStack(spacing: 0) {
                    previewChrome
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            headerSection
                            actionsSection
                            if let state = snapshot.syncState, FeatureFlags.watchSyncEnabled,
                               state.shouldSync || state.state?.lowercased() == "removed" {
                                EpisodeWatchSyncChip(syncState: state, onReenableSync: {
                                    WatchSyncCoordinator.shared.resetEpisodeSyncState(for: $0)
                                })
                            }
                            if let notes = snapshot.description, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text("Show Notes").font(.title3.weight(.bold))
                                    if let parsedShowNotes {
                                        Text(parsedShowNotes)
                                            .font(.body)
                                            .lineSpacing(4)
                                            .textSelection(.enabled)
                                    } else {
                                        Text(notes.strippingHTMLTags()).font(.body)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            secondaryActions
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 28)
                        .frame(maxWidth: 640, alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                .frame(height: max(0, proxy.size.height - bottomClearance) * (bottomClearance == 0 || dynamicTypeSize.isAccessibilitySize ? 1 : Self.cardHeightRatio))
                .frame(maxWidth: .infinity)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24))
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24))
                .shadow(color: .black.opacity(0.2), radius: 20, x: 0, y: -8)
                .padding(.bottom, bottomClearance)
            }
        }
        .tint(appAccent)
        .task(id: episode.objectID) {
            refreshSnapshot()
            await parseShowNotes()
        }
        .task(id: dynamicTypeSize) { await parseShowNotes() }
        .onReceive(ManagedObjectChangeFeed.shared.publisher) { change in
            if snapshot.isAffected(by: change, episodeID: episode.objectID) { refreshSnapshot() }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let playlistViewModel {
                AddToPlaylistSheet(source: .episode(episode), viewModel: playlistViewModel)
            }
        }
    }

    private var previewChrome: some View {
        HStack {
            Text("Episode Details")
                .font(.headline)
            Spacer()
            Button {
                if let onClose { onClose() }
                else { presentationViewModel.dismissEpisodePreview() }
            } label: {
                Image(systemName: "xmark").font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close episode details")
            .accessibilityIdentifier("episode.preview.close")
        }
        .padding(.leading, 20)
        .padding(.trailing, 8)
        .padding(.top, 8)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PodcastArtworkThumbnail(cacheKey: snapshot.artworkCacheKey,
                                    artworkData: snapshot.artworkData, artworkURL: snapshot.artworkURL,
                                    episodeArtworkURL: snapshot.episodeArtworkURL,
                                    size: 120, cornerRadius: 12)
                .accessibilityHidden(true)
            Text(snapshot.title)
                .font(.title2.weight(.bold))
                .foregroundStyle(MartianTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("episode.preview.title")
            VStack(alignment: .leading, spacing: 4) {
                Text(snapshot.podcastTitle).font(.subheadline.weight(.medium))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { metadata }
                    VStack(alignment: .leading, spacing: 4) { metadata }
                }
                .font(.subheadline)
            }
            .foregroundStyle(MartianTheme.textSecondary)
        }
    }

    @ViewBuilder
    private var metadata: some View {
        if let date = snapshot.pubDate { Text(date, style: .date) }
        if snapshot.duration > 0 { Text(formatDuration(snapshot.duration)) }
    }

    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: playEpisode) {
                HStack(spacing: 8) {
                    if isCurrentEpisode && playerViewModel.isLoading { ProgressView() }
                    else { Image(systemName: "play.fill") }
                    Text(isCurrentEpisode && playerViewModel.isLoading ? "Preparing…" : snapshot.currentTime > 0 ? "Resume" : "Play")
                }
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.martianPrimary)
            .disabled(playerViewModel.isLoading)
            .accessibilityIdentifier("episode.preview.play")
            .accessibilityHint(isCurrentlyPlayingSomethingElse ? "Replaces current audio" : "Starts playback on iPhone")

            // Status, progress, failure reason and the Download / Cancel / Retry / Remove action.
            EpisodeDownloadSection(episode: episode, episodeId: snapshot.id, persisted: snapshot.download)
            if isCurrentEpisode {
                Label(playerViewModel.isPlaying ? "Now playing on iPhone" : "Current audio on iPhone", systemImage: "iphone")
                    .font(.subheadline)
                    .foregroundStyle(MartianTheme.textSecondary)
            }
        }
    }

    private var secondaryActions: some View {
        VStack(spacing: 0) {
            if FeatureFlags.playlistsEnabled {
                Button {
                    if playlistViewModel == nil { playlistViewModel = PlaylistViewModel() }
                    showAddToPlaylist = true
                } label: {
                    Label("Add to Playlist", systemImage: "text.badge.plus")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("episode.preview.playlist")
            }
        }
        .buttonStyle(.plain)
    }

    private func refreshSnapshot() {
        guard !episode.isDeleted else { return }
        snapshot = .capture(episode)
    }

    private func playEpisode() {
        guard !playerViewModel.isLoading else { return }
        presentationViewModel.dismissEpisodePreview()
        if let onPlay { onPlay(); return }
        if isCurrentEpisode {
            if !playerViewModel.isPlaying { playerViewModel.play() }
            presentationViewModel.presentFullScreenPlayer()
            return
        }
        let interactionId = PerformanceLogger.shared.startPlaybackSelectionInteraction(for: episode)
        if isCurrentlyPlayingSomethingElse { playerViewModel.pause() }
        presentationViewModel.presentFullScreenPlayer(interactionId: interactionId)
        playerViewModel.loadFreshAndPlay(episode, interactionId: interactionId)
    }

    private var isCurrentlyPlayingSomethingElse: Bool {
        guard let current = playerViewModel.currentPlayable else { return false }
        return current.playableId != snapshot.id
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        let minutes = Int(seconds / 60)
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    private func parseShowNotes() async {
        guard let text = snapshot.description, !text.isEmpty else { return }
        let pointSize = notesFontSize
        let result = await Task.detached(priority: .userInitiated) {
            text.htmlToAttributedString(pointSize: pointSize)
        }.value
        guard !Task.isCancelled, pointSize == notesFontSize else { return }
        parsedShowNotes = result
    }
}
