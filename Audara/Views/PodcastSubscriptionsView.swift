//
//  PodcastSubscriptionsView.swift
//  Audara
//
//  Standalone podcast subscriptions view (extracted from LibraryNavigationView)
//

import SwiftUI
import CoreData

struct PodcastSubscriptionsView: View {
    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    @ObservedObject var viewModel: PodcastViewModel
    @ObservedObject var playlistViewModel: PlaylistViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    var onAddFeed: () -> Void
    var onImportOPML: () -> Void
    @State private var searchText = ""
    @State private var podcastToDelete: Podcast?

    private var isUsingDefaultSort: Bool {
        viewModel.sortOption == .title
    }

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Podcasts")
                    .font(MartianTheme.Typography.pageTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .minimumScaleFactor(0.8)

                Spacer()

                Menu {
                    if FeatureFlags.playlistsEnabled {
                        Button {
                            playlistViewModel.showCreateSheet = true
                        } label: {
                            Label("New Playlist", systemImage: "text.badge.plus")
                        }
                    }
                    Button {
                        onAddFeed()
                    } label: {
                        Label("Add Podcast Feed", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    Button {
                        onImportOPML()
                    } label: {
                        Label("Import OPML", systemImage: "doc.text")
                    }
                } label: {
                    LibraryHeaderActionIcon(
                        systemImage: "plus",
                        tint: appAccent
                    )
                }
                .accessibilityLabel("Add content")
                .accessibilityHint("Add podcast feed or import OPML")

                if !viewModel.podcasts.isEmpty {
                    Menu {
                        ForEach(PodcastSortOption.allCases, id: \.self) { option in
                            Button {
                                viewModel.sortOption = option
                            } label: {
                                if viewModel.sortOption == option {
                                    Label(option.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(option.rawValue)
                                }
                            }
                        }
                    } label: {
                        LibraryHeaderActionIcon(
                            systemImage: "arrow.up.arrow.down",
                            tint: isUsingDefaultSort ? MartianTheme.textSecondary : appAccent
                        )
                    }
                    .accessibilityLabel("Sort podcasts")
                    .accessibilityValue(viewModel.sortOption.rawValue)
                }
            }

            PageSearchBar(
                placeholder: "Search podcasts",
                text: $searchText
            )
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.top, MartianTheme.Layout.topInset(for: screenClass))
        .padding(.bottom, ScrollTitleHeaderLayout.titleBottomSpacing)
    }

    @State private var filteredPodcasts: [Podcast]?

    /// Falls back to viewModel.sortedPodcasts on first render (before .onAppear populates the cache).
    private var currentFilteredPodcasts: [Podcast] {
        filteredPodcasts ?? viewModel.sortedPodcasts
    }

    private func updateFilteredPodcasts() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { filteredPodcasts = viewModel.sortedPodcasts; return }
        filteredPodcasts = viewModel.sortedPodcasts.filter { podcast in
            (podcast.title?.localizedCaseInsensitiveContains(query) ?? false) ||
            (podcast.author?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private var normalizedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchActive: Bool {
        !normalizedSearchText.isEmpty
    }

    private var hasSearchResults: Bool {
        !currentFilteredPodcasts.isEmpty || !viewModel.subscriptionSearchEpisodes.isEmpty
    }

    var body: some View {
        ZStack {
            MartianTheme.backgroundGradient
                .ignoresSafeArea()


            VStack(spacing: 0) {
                headerRow

                if viewModel.podcasts.isEmpty {
                    PodcastEmptyStateView(
                        onAddPodcast: {
                            viewModel.showAddFeedSheet = true
                        },
                        onImportOPML: {
                            viewModel.startOPMLImport = true
                            viewModel.showAddFeedSheet = true
                        }
                    )
                    .padding(.top, 36)
                    Spacer(minLength: 0)
                } else {
                    if isSearchActive, !hasSearchResults, !viewModel.isSearchingSubscriptionEpisodes {
                        PageSearchEmptyState(
                            query: searchText,
                            message: "Try a podcast title, creator name, or episode title."
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List {
                            if isSearchActive {
                                if !currentFilteredPodcasts.isEmpty {
                                    Section {
                                        ForEach(currentFilteredPodcasts) { podcast in
                                            podcastRow(for: podcast)
                                        }
                                    } header: {
                                        SearchResultsSectionHeader(
                                            title: "Podcasts",
                                            systemImage: "antenna.radiowaves.left.and.right",
                                            count: currentFilteredPodcasts.count
                                        )
                                    }
                                }

                                if !viewModel.subscriptionSearchEpisodes.isEmpty {
                                    Section {
                                        ForEach(viewModel.subscriptionSearchEpisodes) { episode in
                                            EpisodeRow(
                                                episode: episode,
                                                viewModel: viewModel,
                                                playerViewModel: playerViewModel,
                                                presentationViewModel: presentationViewModel,
                                                onShowDetail: { playEpisode(for: $0) },
                                                onAddToPlaylist: { playlistViewModel.addSource = .episode(episode) },
                                                showsPodcastTitle: true
                                            )
                                            .martianStandardListRow()
                                        }
                                    } header: {
                                        SearchResultsSectionHeader(
                                            title: "Episodes",
                                            systemImage: "waveform",
                                            count: viewModel.subscriptionSearchEpisodes.count
                                        )
                                    }
                                }

                                if viewModel.isSearchingSubscriptionEpisodes && viewModel.subscriptionSearchEpisodes.isEmpty {
                                    SearchLoadingRow()
                                }
                            } else {
                                if !currentFilteredPodcasts.isEmpty {
                                    Section {
                                        ForEach(currentFilteredPodcasts) { podcast in
                                            podcastRow(for: podcast)
                                        }
                                    } header: {
                                        podcastListHeader
                                    }
                                }
                            }
                        }
                        .martianListScaffold()
                        .refreshable {
                            await viewModel.requestRefresh(trigger: .manualPull, force: true)
                            playlistViewModel.loadPlaylists()
                            if isSearchActive {
                                viewModel.scheduleSubscriptionEpisodeSearch(for: normalizedSearchText, debounce: 0)
                            }
                        }
                        .overlay {
                            if viewModel.isRefreshing {
                                VStack {
                                ProgressView("Refreshing...")
                                        .foregroundColor(MartianTheme.textSecondary)
                                        .padding()
                                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                                    Spacer()
                                }
                                .padding(.top, 8)
                            }
                        }
                    }
                }
            }
            .martianReadableContent()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave).receive(on: RunLoop.main)) { _ in
            playlistViewModel.loadPlaylists()
        }
        .screenLoadTiming("podcasts")
        .onAppear {
            playlistViewModel.loadPlaylists()
            updateFilteredPodcasts()
            if isSearchActive {
                viewModel.scheduleSubscriptionEpisodeSearch(for: normalizedSearchText, debounce: 0)
            }
        }
        .onChange(of: searchText) { _, newValue in
            updateFilteredPodcasts()
            viewModel.scheduleSubscriptionEpisodeSearch(for: newValue, debounce: 0.5)
        }
        .onChange(of: viewModel.sortedPodcasts) { _, _ in
            updateFilteredPodcasts()
            if isSearchActive {
                viewModel.scheduleSubscriptionEpisodeSearch(for: normalizedSearchText, debounce: 0)
            }
        }
        .onChange(of: viewModel.podcasts.count) { _, _ in
            updateFilteredPodcasts()
        }
        // martianListScaffold sets .toolbarBackground(.visible) on the inner List,
        // which causes SwiftUI to reserve nav-bar space and push the header down
        // even when only the background is hidden here. Hide the whole bar so the
        // title sits flush at the top (matching Library, Home, and Discover).
        .toolbar(.hidden, for: .navigationBar)
        .alert(item: $podcastToDelete) { podcast in
            Alert(
                title: Text("Remove Podcast"),
                message: Text("Remove '\(podcast.title ?? "Unknown")' and all downloaded episodes?"),
                primaryButton: .destructive(Text("Remove")) {
                    let objectID = podcast.objectID
                    viewModel.unsubscribe(from: podcast)
                    filteredPodcasts?.removeAll { $0.objectID == objectID }
                    playlistViewModel.loadPlaylists()
                },
                secondaryButton: .cancel()
            )
        }
    }

    private var podcastListHeader: some View {
        PodcastPageSectionHeader(
            title: "Subscribed",
            systemImage: "antenna.radiowaves.left.and.right"
        )
    }

    @ViewBuilder
    private func podcastRow(for podcast: Podcast) -> some View {
        PodcastRow(
            podcast: podcast,
            onFavorite: { viewModel.toggleFavoriteShow(podcast) },
            onRemove: { podcastToDelete = podcast }
        )
        // Wide iPad windows show the show beside this list; compact pushes it as before.
        .podcastDetailRoute(id: podcast.id) {
            NavigationLink(destination: PodcastPreviewView(
                podcast: podcast,
                podcastViewModel: viewModel,
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel
            )) { EmptyView() }
            .opacity(0)
        }
        .martianStandardListRow()
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                podcastToDelete = podcast
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                viewModel.toggleFavoriteShow(podcast)
            } label: {
                Label(podcast.isFavorite ? "Unfavorite Show" : "Favorite Show", systemImage: podcast.isFavorite ? "star.slash" : "star")
            }
            .tint(.yellow)
        }
        .contextMenu {
            Button {
                viewModel.toggleFavoriteShow(podcast)
            } label: {
                Label(podcast.isFavorite ? "Unfavorite Show" : "Favorite Show", systemImage: podcast.isFavorite ? "star.slash" : "star")
            }
        }
    }

    private func playEpisode(for episode: Episode) {
        presentationViewModel.showEpisodePreview(episode)
    }
}

private struct SearchResultsSectionHeader: View {
    @Environment(\.screenClass) private var screenClass
    @Environment(\.appAccent) private var appAccent
    let title: String
    let systemImage: String
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            MartianSymbolIcon(systemName: systemImage, role: .sectionHeader, tint: appAccent)
            Text(title)
                .font(MartianTheme.Typography.sectionTitle)
                .foregroundColor(MartianTheme.textPrimary)
            Spacer()
            Text("\(count) \(count == 1 ? "result" : "results")")
                .font(MartianTheme.Typography.chip)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.bottom, ScrollTitleHeaderLayout.sectionBottomSpacing)
        .frame(maxWidth: .infinity)
        .background(ScrollTitleSectionBackground())
        .listRowInsets(EdgeInsets())
        .textCase(nil)
    }
}

private struct PodcastPageSectionHeader<Trailing: View>: View {
    @Environment(\.screenClass) private var screenClass
    @Environment(\.appAccent) private var appAccent
    let title: String
    let systemImage: String
    @ViewBuilder var trailing: () -> Trailing

    init(
        title: String,
        systemImage: String,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.systemImage = systemImage
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 6) {
            MartianSymbolIcon(systemName: systemImage, role: .sectionHeader, tint: appAccent)
            Text(title)
                .font(MartianTheme.Typography.sectionTitle)
                .foregroundColor(MartianTheme.textPrimary)
            Spacer()
            trailing()
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.bottom, ScrollTitleHeaderLayout.sectionBottomSpacing)
        .frame(maxWidth: .infinity)
        .background(ScrollTitleSectionBackground())
        .listRowInsets(EdgeInsets())
        .textCase(nil)
    }
}

private extension PodcastPageSectionHeader where Trailing == EmptyView {
    init(title: String, systemImage: String) {
        self.init(title: title, systemImage: systemImage) {
            EmptyView()
        }
    }
}

private struct SearchLoadingRow: View {
    @Environment(\.screenClass) private var screenClass

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("Searching episodes...")
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.vertical, 12)
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }
}

// MARK: - Podcast Row

 struct PodcastRow: View {
    @ObservedObject var podcast: Podcast
    var onFavorite: (() -> Void)? = nil
    var onRemove: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: MartianTheme.Layout.rowContentSpacing) {
            PodcastArtworkWithFavoriteBadge(
                cacheKey: podcast.id?.uuidString ?? "",
                artworkData: podcast.artworkData,
                artworkURL: podcast.artworkURL,
                size: MartianTheme.Layout.rowArtworkSize,
                cornerRadius: MartianTheme.Layout.rowArtworkCornerRadius,
                placeholderSymbolFont: .body,
                isFavorite: podcast.isFavorite
            )
            .adSkipShowBadge(for: podcast)

            VStack(alignment: .leading, spacing: MartianTheme.Layout.listRowTextVStackSpacing) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(podcast.title ?? "Unknown Podcast")
                        .font(MartianTheme.Typography.listRowTitle)
                        .foregroundStyle(MartianTheme.textPrimary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)

                    if podcast.isFavorite {
                        FavoritePodcastTitleIndicator()
                    }
                }

                HStack {
                    if let author = podcast.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
                        Text(author)
                            .font(MartianTheme.Typography.listRowMeta)
                            .foregroundStyle(MartianTheme.textSecondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    }
                }
            }

            Spacer(minLength: 0)
            if onFavorite != nil || onRemove != nil {
                Menu {
                    if let onFavorite {
                        Button(action: onFavorite) {
                            Label(podcast.isFavorite ? "Unfavorite Show" : "Favorite Show", systemImage: podcast.isFavorite ? "star.slash" : "star")
                        }
                    }
                    if let onRemove {
                        Button(role: .destructive, action: onRemove) {
                            Label("Unsubscribe", systemImage: "minus.circle")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Manage \(podcast.title ?? "podcast")")
            }
        }
        .martianRowSurface()
        .accessibilityElement(children: .contain)
        .accessibilityValue(podcast.isFavorite ? "Favorited podcast" : "Not favorited")
    }
}

private struct PodcastArtworkWithFavoriteBadge: View {
    let cacheKey: String
    let artworkData: Data?
    let artworkURL: String?
    let size: CGFloat
    let cornerRadius: CGFloat
    var clipShape: AnyShape? = nil
    var placeholderSymbolFont: Font = .body
    let isFavorite: Bool

    var body: some View {
        PodcastArtworkThumbnail(
            cacheKey: cacheKey,
            artworkData: artworkData,
            artworkURL: artworkURL,
            size: size,
            cornerRadius: cornerRadius,
            clipShape: clipShape,
            placeholderSymbolFont: placeholderSymbolFont,
            showsFavoriteBadge: isFavorite
        )
        .frame(width: size, height: size)
        .clipped()
    }
}

struct FavoritePodcastBadge: View {
    var size: CGFloat = 22
    var font: Font = .caption2.weight(.bold)

    var body: some View {
        Image(systemName: "star.fill")
            .font(font)
            .symbolRenderingMode(.monochrome)
            .foregroundColor(.black)
            .frame(width: size, height: size)
            .background(
                Circle()
                    .fill(Color.yellow)
                    .overlay {
                        Circle()
                            .stroke(.black.opacity(0.35), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.32), radius: 2, x: 0, y: 1)
            )
            .accessibilityHidden(true)
    }
}

private struct FavoritePodcastTitleIndicator: View {
    var body: some View {
        Image(systemName: "star.fill")
            .font(.caption.weight(.bold))
            .foregroundColor(.yellow)
            .accessibilityHidden(true)
    }
}

// MARK: - Podcast Artwork Thumbnail

struct PodcastArtworkThumbnail: View {
    let cacheKey: String
    let artworkData: Data?
    let artworkURL: String?
    var fallbackArtworkURL: String? = nil
    /// The episode's own artwork, when it differs from the show's
    /// (`EpisodeArtworkSelection.episodeURL`). Shown over the show artwork, which
    /// stays visible while it loads or if it fails.
    var episodeArtworkURL: String? = nil
    let size: CGFloat
    let cornerRadius: CGFloat
    /// Override the clip shape. When non-nil (e.g. flush-artwork rows), the provided shape
    /// is used instead of the default RoundedRectangle(cornerRadius:).
    var clipShape: AnyShape? = nil
    var placeholderSymbolName: String = "mic.fill"
    var placeholderSymbolFont: Font = .body
    var showsFavoriteBadge: Bool = false
    @Environment(\.appAccent) private var appAccent
    @Environment(\.displayScale) private var displayScale

    /// Pixels needed to show the image at `size` points, rounded up to a shared bucket so
    /// rows of slightly different sizes reuse one cached thumbnail.
    private var thumbnailPixelSize: Int {
        Int((size * max(displayScale, 1) / 32).rounded(.up)) * 32
    }

    var placeholderFillColor: Color { appAccent.opacity(0.3) }
    var placeholderSymbolColor: Color { appAccent }

    @State private var resolvedArtwork: UIImage?

    var body: some View {
        Group {
            if let episodeURL = episodeArtworkURL.flatMap(normalizedArtworkURLString).flatMap(URL.init(string:)) {
                CachedAsyncImage(url: episodeURL, maxPixelSize: thumbnailPixelSize) { image in
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } placeholder: { _ in
                    showArtwork
                }
            } else {
                showArtwork
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .clipShape(clipShape ?? AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)))
        .overlay(alignment: .topTrailing) {
            if showsFavoriteBadge {
                FavoritePodcastBadge(
                    size: favoriteBadgeSize,
                    font: favoriteBadgeFont
                )
                    .padding(favoriteBadgePadding)
            }
        }
        .task(id: resolvedCacheKey) {
            if let cached = ArtworkCache.shared.cachedImageOnly(for: resolvedCacheKey) {
                resolvedArtwork = cached
                return
            }
            guard let data = artworkData else { return }
            let (img, _) = await ArtworkCache.shared.prepareImageAndAccentColor(for: resolvedCacheKey, data: data)
            resolvedArtwork = img
        }
    }

    /// The show's artwork: stored bytes, then its link, then the placeholder.
    @ViewBuilder
    private var showArtwork: some View {
        Group {
            if let uiImage = resolvedArtwork {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if let remoteURL = preferredRemoteURL {
                CachedAsyncImage(url: remoteURL, maxPixelSize: thumbnailPixelSize) { image in
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } placeholder: { failed in
                    if failed {
                        placeholder
                    } else {
                        placeholder
                            .overlay(ProgressView().tint(MartianTheme.textSecondary))
                    }
                }
            } else {
                placeholder
            }
        }
    }

    private var resolvedCacheKey: String {
        let trimmed = cacheKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }

        if let primary = normalizedArtworkURLString(artworkURL) {
            return primary
        }

        if let fallback = normalizedArtworkURLString(fallbackArtworkURL) {
            return fallback
        }

        return "podcast-artwork-placeholder"
    }

    private var favoriteBadgePadding: CGFloat {
        max(2, min(6, size * 0.06))
    }

    private var favoriteBadgeSize: CGFloat {
        min(max(size * 0.24, 12), 20)
    }

    private var favoriteBadgeFont: Font {
        .system(size: max(7, favoriteBadgeSize * 0.54), weight: .bold)
    }

    private var preferredRemoteURL: URL? {
        if let primary = normalizedArtworkURLString(artworkURL), let url = URL(string: primary) {
            return url
        }
        if let fallback = normalizedArtworkURLString(fallbackArtworkURL), let url = URL(string: fallback) {
            return url
        }
        return nil
    }

    private var placeholder: some View {
        // When a custom clipShape is used (flush-artwork rows), the clip shape handles
        // corner rounding — use a plain Rectangle here to avoid double-radius artefacts.
        Group {
            if clipShape != nil {
                Rectangle()
                    .fill(placeholderFillColor)
            } else {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(placeholderFillColor)
            }
        }
        .overlay(
            Image(systemName: placeholderSymbolName)
                .font(placeholderSymbolFont)
                .foregroundColor(placeholderSymbolColor)
        )
    }

    private func normalizedArtworkURLString(_ rawValue: String?) -> String? {
        guard let trimmed = rawValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }

        let candidate = trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
        guard URL(string: candidate) != nil else {
            return nil
        }
        return candidate
    }
}
