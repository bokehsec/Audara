import SwiftUI
import UIKit

struct MiniPlayerView: View {
    static let height: CGFloat = 74

    @Environment(\.appAccent) private var appAccent

    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    let artworkNamespace: Namespace.ID
    var isNativeAccessory = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            Button { presentationViewModel.expandFromMini() } label: {
                HStack(spacing: 12) {
                    artworkView
                    VStack(alignment: .leading, spacing: 5) {
                        Text(playerViewModel.miniPlayerTitle)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(MartianTheme.textPrimary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        if !dynamicTypeSize.isAccessibilitySize {
                            // Same rule as the full player: the author, else the generic label. A book with
                            // several sections keeps its "Chapter 2 of 12" position; a single-file book
                            // no longer reads "Segment 1 of 1".
                            Text(playerViewModel.currentAudiobook != nil && playerViewModel.playbackSections.count > 1
                                 ? playerViewModel.sectionLabel
                                 : PlayerDisplayText.subtitle(author: playerViewModel.currentPlayable?.playableAuthor,
                                                              fallback: playerViewModel.miniPlayerSecondaryLabel))
                                .font(.footnote)
                                .foregroundStyle(MartianTheme.textSecondary)
                                .lineLimit(1)
                            if !isNativeAccessory {
                                MiniPlayerProgressBar(playerViewModel: playerViewModel, tint: appAccent)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open player: \(playerViewModel.miniPlayerTitle)")
            .accessibilityIdentifier("miniPlayer.open")
            .accessibilityAction(named: "Stop playback") { playerViewModel.stop() }
            playPauseButton
        }
        // Keep the mini-player compact: its text stops growing at the first accessibility size.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, isNativeAccessory ? 12 : 14)
        .padding(.vertical, isNativeAccessory ? 6 : 12)
        .background {
            if !isNativeAccessory {
                RoundedRectangle(cornerRadius: MartianTheme.Layout.playerMiniCornerRadius, style: .continuous)
                    .fill(MartianTheme.surface)
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.1), radius: 10, x: 0, y: 4)
            }
        }
        .contentShape(.contextMenuPreview, RoundedRectangle(
            cornerRadius: isNativeAccessory ? 20 : MartianTheme.Layout.playerMiniCornerRadius,
            style: .continuous
        ))
        .contextMenu {
            Button("Open Player", systemImage: "chevron.up") {
                presentationViewModel.expandFromMini()
            }
            .accessibilityIdentifier("miniPlayer.menu.open")
            Button("Stop Playback", systemImage: "stop.fill", role: .destructive) {
                stopPlayback()
            }
            .accessibilityIdentifier("miniPlayer.menu.stop")
        }
        .padding(.horizontal, isNativeAccessory ? 0 : 12)
        .frame(minHeight: isNativeAccessory ? 56 : Self.height)
    }

    /// Same behaviour as the full player's "Stop Playback" menu item.
    private func stopPlayback() {
        playerViewModel.stop()
        presentationViewModel.hideMiniPlayer()
    }

    private var artworkView: some View {
        Group {
            if let uiImage = playerViewModel.artworkImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    RoundedRectangle(
                        cornerRadius: 12,
                        style: .continuous
                    )
                    .fill(MartianTheme.Fill.picker)

                    Image(systemName: fallbackArtworkSymbol)
                        .font(.title3.weight(.semibold))
                        .foregroundColor(MartianTheme.textSecondary)
                }
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if playerViewModel.miniPlayerFavoritePodcast {
                FavoritePodcastBadge()
                    .dynamicTypeSize(...DynamicTypeSize.large)
                    .padding(3)
            }
        }
        .matchedGeometryEffect(id: "playbackArtwork", in: artworkNamespace)
    }

    private var playPauseButton: some View {
        Button {
            if playerViewModel.isPlaying {
                PerformanceLogger.shared.markPodcastStartupPauseRequested(
                    for: playerViewModel.currentPlayable?.playableId
                )
                playerViewModel.pause()
            } else {
                playerViewModel.play()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(MartianTheme.Fill.picker)
                if playerViewModel.isBuffering {
                    ProgressView()
                        .tint(MartianTheme.textPrimary)
                } else {
                    Image(systemName: playerViewModel.isPlaying ? "pause.fill" : "play.fill")
                        .font(.headline.weight(.bold))
                        .foregroundColor(MartianTheme.textPrimary)
                        .offset(x: playerViewModel.isPlaying ? 0 : 1)
                }
            }
            .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel(playerViewModel.isPlaying ? "Pause" : "Play")
        .accessibilityValue(playerViewModel.isBuffering ? "Loading" : "")
        .accessibilityIdentifier("miniPlayer.playPause")
    }

    private var fallbackArtworkSymbol: String {
        switch playerViewModel.currentPlayable?.playableType {
        case .podcastEpisode:
            return "mic.fill"
        default:
            return "book.fill"
        }
    }


}

private struct MiniPlayerProgressBar: View {
    var playerViewModel: PlayerViewModel
    var tint: Color

    private var progressBackground: Color { MartianTheme.separator.opacity(0.18) }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(progressBackground)
                Capsule()
                    .fill(tint)
                    .frame(width: max(0, proxy.size.width * playerViewModel.sectionProgress))
            }
        }
        .frame(height: 4)
        .accessibilityLabel(playerViewModel.sectionLabel)
        .accessibilityValue("\(Int(playerViewModel.sectionProgress * 100)) percent")
    }
}

private struct MiniPlayerPreviewContainer: View {
    @Namespace private var namespace

    var body: some View {
        let context = PersistenceController.shared.container.viewContext
        let playerVM = PlayerViewModel(viewContext: context)
        let presentationVM = PlayerPresentationViewModel()

        return VStack {
            Spacer()
            MiniPlayerView(
                playerViewModel: playerVM,
                presentationViewModel: presentationVM,
                artworkNamespace: namespace
            )
        }
        .background(Color.gray.opacity(0.1))
    }
}

#Preview {
    MiniPlayerPreviewContainer()
}
