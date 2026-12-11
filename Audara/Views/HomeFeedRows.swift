//
//  HomeFeedRows.swift
//  Audara
//

import SwiftUI

struct ListeningCarouselSectionHeader<Action: View>: View {
    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    let title: String
    var systemImage = "play.circle.fill"
    @ViewBuilder var action: Action

    var body: some View {
        HStack(spacing: 6) {
            if !systemImage.isEmpty {
                MartianSymbolIcon(systemName: systemImage, role: .sectionHeader, tint: appAccent)
            }
            Text(title)
                .font(MartianTheme.Typography.sectionTitle)
                .foregroundColor(MartianTheme.textPrimary)
            Spacer()
            action
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.bottom, MartianTheme.Layout.sectionInnerGap(for: screenClass))
        .frame(maxWidth: .infinity)
        .background(ScrollTitleSectionBackground())
        .listRowInsets(EdgeInsets())
        .textCase(nil)
    }
}

/// The Home hierarchy uses value-only rows, with separate browsing and listening targets.
///
/// Equatable on the values that change what is drawn (the closures only forward to stable
/// objects), and applied with `.equatable()`, so Home rows do not re-run their bodies every
/// time the list around them updates. The current row still follows the player through the
/// observable properties its own body reads.
struct HomeListeningRow: View, Equatable {
    /// The big first Continue Listening card; every other row uses the shared row artwork size.
    static let prominentArtworkSize: CGFloat = 96

    static func == (lhs: HomeListeningRow, rhs: HomeListeningRow) -> Bool {
        lhs.item == rhs.item
            && lhs.playerViewModel === rhs.playerViewModel
            && lhs.prominent == rhs.prominent
            && lhs.isPreparing == rhs.isPreparing
            && lhs.isRemovalMode == rhs.isRemovalMode
    }

    let item: HomeListeningSnapshot
    var playerViewModel: PlayerViewModel? = nil
    var prominent = false
    var isPreparing = false
    var isRemovalMode = false
    let onDetails: () -> Void
    let onResume: () -> Void
    let onRemove: () -> Void
    let onMarkPlayed: () -> Void
    let onAddToPlaylist: () -> Void
    let onDownload: (EpisodeDownloadAction) -> Void
    // Only the current row receives a player, isolating progress ticks from the rest of Home.
    var body: some View {
        var displayItem = item
        if let playerViewModel {
            // The player reports zero duration while loading; keep the saved values until it knows.
            if playerViewModel.duration > 0 {
                displayItem.duration = playerViewModel.duration
                displayItem.currentTime = playerViewModel.currentTime
            }
        }
        return HomeListeningRowContent(
            item: displayItem, prominent: prominent,
            isPreparing: isPreparing || (playerViewModel?.isLoading ?? false),
            isPlaying: playerViewModel?.isPlaying ?? false,
            isCurrent: playerViewModel != nil,
            isRemovalMode: isRemovalMode,
            onDetails: onDetails, onResume: onResume, onRemove: onRemove,
            onMarkPlayed: onMarkPlayed, onAddToPlaylist: onAddToPlaylist, onDownload: onDownload
        )
    }
}

private struct HomeListeningRowContent: View {
    let item: HomeListeningSnapshot
    let prominent: Bool
    let isPreparing: Bool
    let isPlaying: Bool
    let isCurrent: Bool
    let isRemovalMode: Bool
    let onDetails: () -> Void
    let onResume: () -> Void
    let onRemove: () -> Void
    let onMarkPlayed: () -> Void
    let onAddToPlaylist: () -> Void
    let onDownload: (EpisodeDownloadAction) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.appAccent) private var appAccent

    private var accessible: Bool { dynamicTypeSize.isAccessibilitySize }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: prominent ? .top : .center, spacing: 8) {
                // The whole row (artwork + text) is one control that opens Details.
                Button(action: onDetails) {
                    headerLayout {
                        artwork
                        VStack(alignment: .leading, spacing: 4) {
                            if let nextLabel = item.nextInPlaylistLabel {
                                Text(nextLabel)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(appAccent)
                                    .lineLimit(accessible ? nil : 1)
                                    .multilineTextAlignment(.leading)
                            }
                            Text(item.title)
                                .font(prominent ? .headline : MartianTheme.Typography.listRowTitle)
                                .foregroundStyle(MartianTheme.textPrimary)
                                .lineLimit(accessible ? nil : 2)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 6) {
                                Text(item.metadataLabel)
                                    .font(MartianTheme.Typography.listRowMeta)
                                    .foregroundStyle(MartianTheme.textSecondary)
                                    .lineLimit(accessible ? nil : 1)
                                if !item.isAudiobook {
                                    EpisodeDownloadGlyph(episodeId: item.id, persisted: item.download)
                                }
                            }
                            if !item.isAudiobook {
                                EpisodeDownloadFailureLine(episodeId: item.id, persisted: item.download)
                            }
                            if item.duration > 0 && item.currentTime > 0 {
                                ProgressView(value: item.progress).tint(appAccent)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.nextInPlaylistLabel.map { "\($0). \(item.title), \(item.metadataLabel)" } ?? "\(item.title), \(item.metadataLabel)")
                .accessibilityValue(isCurrent ? "Now playing" : "")
                .accessibilityHint("Opens details")
                if !accessible { trailingControl }
            }
            if accessible {
                HStack {
                    if isCurrent { NowPlayingIndicator(isPlaying: isPlaying) }
                    Spacer()
                    if isRemovalMode { removeButton } else { optionsMenu }
                }
            }
        }
        .martianRowSurface()
        .martianPlayedState(item.isPlayed)
        .contextMenu { menuItems }
        .accessibilityActions { menuItems }
    }

    private var headerLayout: AnyLayout {
        accessible
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: prominent ? .top : .center, spacing: MartianTheme.Layout.rowContentSpacing))
    }

    /// Removal button while editing, otherwise a passive now-playing marker for the loaded row.
    @ViewBuilder private var trailingControl: some View {
        if isRemovalMode { removeButton }
        else if isCurrent { NowPlayingIndicator(isPlaying: isPlaying) }
    }

    private var artwork: some View {
        let size: CGFloat = prominent && !dynamicTypeSize.isAccessibilitySize
            ? HomeListeningRow.prominentArtworkSize : MartianTheme.Layout.rowArtworkSize
        return PodcastArtworkThumbnail(
            cacheKey: item.artwork.cacheKey ?? item.id.uuidString,
            artworkData: item.artwork.data, artworkURL: item.artwork.url,
            episodeArtworkURL: item.artwork.episodeURL,
            size: size, cornerRadius: MartianTheme.Layout.rowArtworkCornerRadius,
            placeholderSymbolName: item.isAudiobook ? "book.fill" : "mic.fill",
            showsFavoriteBadge: item.artwork.isFavorite
        )
        .frame(width: size, height: size)
        .storytellerSourceBadge(item.artwork.isFromStoryteller, size: 24, padding: 5)
        .adSkipBadge(episodeID: item.isAudiobook ? nil : item.id, size: prominent ? 20 : 17)
    }

    private var playActionTitle: String {
        isPreparing ? "Preparing…" : (isPlaying ? "Pause" : (item.currentTime > 0 ? "Resume" : "Play"))
    }

    private var removeButton: some View {
        Button("Remove", systemImage: "minus.circle", action: onRemove)
            .labelStyle(.iconOnly)
            .frame(minWidth: 44, minHeight: 44)
            .foregroundStyle(MartianTheme.statusError)
            .accessibilityLabel("Remove \(item.title)")
    }

    @ViewBuilder private var menuItems: some View {
        Button(playActionTitle, systemImage: isPlaying ? "pause.fill" : "play.fill", action: onResume)
            .disabled(isPreparing)
        Button("Details", systemImage: "info.circle", action: onDetails)
        if FeatureFlags.playlistsEnabled && !item.isAudiobook {
            Button("Add to Playlist", systemImage: "text.badge.plus", action: onAddToPlaylist)
        }
        if !item.isAudiobook {
            EpisodeDownloadMenuItems(episodeId: item.id, persisted: item.download, perform: onDownload)
        }
        Button(item.isPlayed ? "Mark Unplayed" : "Mark Played", systemImage: "checkmark.circle", action: onMarkPlayed)
        Button("Remove", systemImage: "minus.circle", action: onRemove)
    }

    private var optionsMenu: some View {
        Menu {
            menuItems
        } label: {
            Image(systemName: "ellipsis")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .foregroundStyle(MartianTheme.textSecondary)
        .accessibilityLabel("More options for \(item.title)")
    }
}

/// Non-interactive "this row is loaded in the player" marker. Animates only while audio plays.
struct NowPlayingIndicator: View {
    let isPlaying: Bool
    @Environment(\.appAccent) private var appAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "waveform")
            .font(.body.weight(.semibold))
            .foregroundStyle(appAccent)
            .symbolEffect(.variableColor.iterative, options: .repeating, isActive: isPlaying && !reduceMotion)
            .frame(minWidth: 28, minHeight: 44)
            .accessibilityHidden(true)
    }
}

/// Small observing child for plain-snapshot rows: only this view re-renders when the loaded
/// item or play state changes. It never reads time-based properties.
struct NowPlayingRowMarker: View {
    let playerViewModel: PlayerViewModel
    let playableId: UUID?

    var body: some View {
        if let playableId, playerViewModel.currentPlayable?.playableId == playableId {
            NowPlayingIndicator(isPlaying: playerViewModel.isPlaying)
        }
    }
}

/// First item of a row's long-press menu: Play / Resume, or Pause while that item is playing.
/// A small child view so only the menu item observes the player.
struct RowPlayMenuButton: View {
    let playerViewModel: PlayerViewModel
    let playableId: UUID?
    let hasProgress: Bool
    let onPlay: () -> Void

    var body: some View {
        if let playableId, playerViewModel.currentPlayable?.playableId == playableId, playerViewModel.isPlaying {
            Button("Pause", systemImage: "pause.fill") { playerViewModel.pause() }
        } else {
            Button(hasProgress ? "Resume" : "Play", systemImage: "play.fill", action: onPlay)
        }
    }
}
