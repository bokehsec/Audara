//
//  PodcastDetailView.swift
//  Audara
//
//  Unified podcast detail screen for subscribed and discovery
//

import SwiftUI
import CoreData
import Combine

struct PodcastDetailView: View {
    private static let sectionHeaderToContentSpacing: CGFloat = 12

    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass

    let source: PodcastDetailSource
    @ObservedObject var podcastViewModel: PodcastViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    var playlistTarget: Playlist?

    @StateObject private var detailViewModel: PodcastDetailViewModel
    /// Builds the `PlaylistViewModel` only when playlist UI is first used (add-to-playlist
    /// sheet, playlist-picker mode); its init fetches and registers observers.
    @StateObject private var lazyPlaylist = LazyPlaylistViewModel()
    @State private var addSource: PlaylistAddSource?
    /// "New Playlist from Episodes…": the name sheet, the playlist it made (held until
    /// that sheet closes), and the episode picker opened on it.
    @State private var showNewPlaylistNameSheet = false
    @State private var pendingNewPlaylist: Playlist?
    @State private var newPlaylistPickerTarget: PlaylistAddItemsTarget?
    /// Whether the subscribed show is serial; resolved once per episode load so rows
    /// never scan `podcast.episodes` while drawing.
    @State private var isSerialShow = false

    @State private var selectedPreviewEpisode: PreviewEpisode?
    @State private var isHeaderScrolledAway = false
    @State private var searchText = ""
    @State private var showDownloadError = false
    @State private var downloadErrorMessage = ""
    @State private var showUnsubscribeConfirmation = false
    @State private var addingPreviewEpisodeID: String?
    /// Season section IDs the user has collapsed. Empty by default, so every
    /// season starts expanded; collapsing is opt-in and lasts for this visit.
    @State private var collapsedSectionIDs: Set<String> = []
    @AppStorage("autoDownloadNewEpisodes") private var autoDownloadNewEpisodes = false
    @Environment(\.dismiss) private var dismiss

    private var isPickerMode: Bool { playlistTarget != nil }

    private var playlistViewModel: PlaylistViewModel { lazyPlaylist.viewModel }

    init(
        source: PodcastDetailSource,
        podcastViewModel: PodcastViewModel,
        playerViewModel: PlayerViewModel,
        presentationViewModel: PlayerPresentationViewModel,
        playlistTarget: Playlist? = nil
    ) {
        self.source = source
        self.podcastViewModel = podcastViewModel
        self.playerViewModel = playerViewModel
        self.presentationViewModel = presentationViewModel
        self.playlistTarget = playlistTarget
        _detailViewModel = StateObject(wrappedValue: PodcastDetailViewModel(source: source, podcastViewModel: podcastViewModel))
    }

    var body: some View {
        ZStack {
            MartianTheme.backgroundGradient
                .ignoresSafeArea()

            detailList
                .martianReadableContent()
        }
        // The show's name appears in the bar only once the in-content title has scrolled away.
        .navigationTitle(isHeaderScrolledAway ? detailViewModel.displayTitle : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isPickerMode, let playlist = playlistTarget {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        if let podcast = effectiveSubscribedPodcast {
                            playlistViewModel.toggle(.podcast(podcast), in: playlist)
                        }
                    } label: {
                        Text("Add All")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(appAccent)
                    }
                }
            } else {
                if let podcast = effectiveSubscribedPodcast, detailViewModel.isSubscribed {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        managementMenu(for: podcast)
                    }
                }
            }
        }
        .alert("Error", isPresented: errorAlertBinding) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(detailViewModel.errorMessage ?? "An unknown error occurred")
        }
        .sheet(item: $selectedPreviewEpisode) { episode in
            let artwork = EpisodeArtworkSelection.resolve(
                episodeArtworkURL: episode.artworkURL,
                showArtworkURL: detailViewModel.displayArtworkURL,
                showArtworkData: detailViewModel.displayArtworkData
            )
            DiscoveryEpisodeDetails(
                episode: episode,
                podcastTitle: detailViewModel.displayTitle,
                artworkData: artwork.showData,
                artworkURL: artwork.showURL,
                episodeArtworkURL: artwork.episodeURL,
                onPlay: {
                    selectedPreviewEpisode = nil
                    playEpisode(for: episode)
                }
            )
        }
        .sheet(item: $addSource) { source in
            AddToPlaylistSheet(source: source, viewModel: playlistViewModel)
        }
        .sheet(isPresented: $showNewPlaylistNameSheet, onDismiss: {
            // Open the picker only after the name sheet has gone, so the two never overlap.
            if let playlist = pendingNewPlaylist {
                pendingNewPlaylist = nil
                newPlaylistPickerTarget = PlaylistAddItemsTarget(playlist: playlist)
            }
        }) {
            PlaylistNameSheet(
                title: "New Playlist",
                initialTitle: detailViewModel.displayTitle,
                actionTitle: "Create"
            ) { title in
                pendingNewPlaylist = playlistViewModel.createPlaylist(title: title)
            }
        }
        .sheet(item: $newPlaylistPickerTarget) { target in
            if let podcast = effectiveSubscribedPodcast {
                NewPlaylistEpisodePicker(
                    podcast: podcast,
                    playlist: target.playlist,
                    podcastViewModel: podcastViewModel,
                    playerViewModel: playerViewModel,
                    presentationViewModel: presentationViewModel
                )
            }
        }
        .alert("Playlist Error", isPresented: Binding(
            get: { lazyPlaylist.existing?.errorMessage != nil },
            set: { if !$0 { lazyPlaylist.existing?.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(lazyPlaylist.existing?.errorMessage ?? "")
        }
        .confirmationDialog(
            "Unsubscribe?",
            isPresented: $showUnsubscribeConfirmation,
            titleVisibility: .visible
        ) {
            Button("Unsubscribe", role: .destructive) {
                detailViewModel.unsubscribe()
                if case .subscribed = source {
                    dismiss()
                }
            }
        } message: {
            Text("This will remove the podcast and all downloaded episodes.")
        }
        .screenLoadTiming(isSubscribedSource ? "podcastDetail" : "podcastPreview", isReady: isEpisodeListReady)
        .onAppear {
            loadSubscribedEpisodesIfNeeded()
        }
        .onChange(of: effectiveSubscribedPodcast?.objectID) { _, _ in
            loadSubscribedEpisodesIfNeeded()
        }
        .onChange(of: podcastViewModel.episodes) { _, _ in
            recomputeIsSerial()
        }
    }

    private var fixedPodcastHeader: some View {
        PodcastDetailHeader(
            title: detailViewModel.displayTitle,
            author: detailViewModel.displayAuthor,
            description: detailViewModel.displayDescription,
            artworkData: detailViewModel.displayArtworkData,
            artworkURL: detailViewModel.displayArtworkURL,
            cacheKey: detailViewModel.displayArtworkCacheKey,
            isFavorite: effectiveSubscribedPodcast?.isFavorite ?? false,
            showSubscribeCTA: !detailViewModel.isSubscribed,
            isSubscribing: detailViewModel.isSubscribing,
            onSubscribe: {
                Task { await detailViewModel.subscribe() }
            }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MartianTheme.background.opacity(0.98))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(MartianTheme.separator)
                .frame(height: 0.5)
        }
    }

    private var detailList: some View {
        List {
            fixedPodcastHeader
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            if isLoadingEpisodes {
                loadingRow()
            } else if let errorMessage = previewInlineErrorMessage {
                errorRow(message: errorMessage)
            } else if let podcast = effectiveSubscribedPodcast {
                if isSearchingSubscribedEpisodes {
                    loadingRow()
                } else if filteredSubscribedEpisodes.isEmpty {
                    emptyEpisodesRow(message: emptyEpisodesMessage)
                } else {
                    subscribedEpisodeSectionsContent(for: podcast)
                }
                if podcastViewModel.isLoadingMoreEpisodes {
                    loadingRow()
                }
            } else if filteredPreviewEpisodes.isEmpty {
                emptyEpisodesRow(message: emptyEpisodesMessage)
            } else {
                previewEpisodeSectionsContent()
                if detailViewModel.isLoadingMorePreviewEpisodes {
                    loadingRow()
                }
            }
        }
        .martianListScaffold()
        .environment(\.defaultMinListHeaderHeight, 0)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 96
        } action: { _, scrolledAway in
            isHeaderScrolledAway = scrolledAway
        }
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search episodes"
        )
        .refreshable {
            await refreshContent()
        }
        .task {
            if effectiveSubscribedPodcast == nil {
                await detailViewModel.loadFeedIfNeeded()
            }
        }
        .onChange(of: searchText) { _, _ in
            guard let podcast = effectiveSubscribedPodcast else { return }
            podcastViewModel.schedulePodcastEpisodeSearch(
                for: normalizedSearchText,
                in: podcast
            )
        }
        .onDisappear {
            podcastViewModel.clearPodcastEpisodeSearch()
        }
        .alert("Download Error", isPresented: $showDownloadError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(downloadErrorMessage)
        }
    }

    private var effectiveSubscribedPodcast: Podcast? {
        switch source {
        case .subscribed(let podcast):
            return podcast
        case .discovered:
            return detailViewModel.subscribedPodcast
        }
    }

    private var errorAlertBinding: Binding<Bool> {
        Binding(
            get: { detailViewModel.errorMessage != nil },
            set: { newValue in
                if !newValue {
                    detailViewModel.errorMessage = nil
                }
            }
        )
    }

    private var normalizedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// While searching, results come from a database query over the podcast's
    /// whole catalog rather than the pages loaded so far — otherwise a long
    /// show's older episodes would be invisible to search.
    private var filteredSubscribedEpisodes: [Episode] {
        guard !normalizedSearchText.isEmpty else { return podcastViewModel.episodes }
        return podcastViewModel.podcastSearchEpisodes
    }

    private var filteredPreviewEpisodes: [PreviewEpisode] {
        filterPreviewEpisodes(detailViewModel.previewEpisodes)
    }

    private var isSubscribedSource: Bool {
        if case .subscribed = source { return true }
        return false
    }

    /// The episode list shows episodes, an empty message or an error (not a spinner).
    private var isEpisodeListReady: Bool {
        effectiveSubscribedPodcast != nil || !detailViewModel.previewEpisodes.isEmpty
            || previewInlineErrorMessage != nil
    }

    private var isLoadingEpisodes: Bool {
        effectiveSubscribedPodcast == nil && detailViewModel.isLoading
    }

    /// True while a catalog search is in flight, so the list shows a spinner
    /// instead of briefly claiming there are no matches.
    private var isSearchingSubscribedEpisodes: Bool {
        !normalizedSearchText.isEmpty && podcastViewModel.isSearchingPodcastEpisodes
    }

    private var previewInlineErrorMessage: String? {
        guard effectiveSubscribedPodcast == nil, detailViewModel.previewEpisodes.isEmpty else { return nil }
        return detailViewModel.errorMessage
    }

    private var subscribedEpisodeSections: [PodcastEpisodeSection<Episode>] {
        PodcastEpisodeOrdering.displaySections(
            for: filteredSubscribedEpisodes,
            showType: effectiveSubscribedPodcast?.showType,
            isSearching: !normalizedSearchText.isEmpty
        )
    }

    private var previewEpisodeSections: [PodcastEpisodeSection<PreviewEpisode>] {
        PodcastEpisodeOrdering.displaySections(
            for: filteredPreviewEpisodes,
            showType: detailViewModel.previewShowType,
            isSearching: !normalizedSearchText.isEmpty
        )
    }

    private var emptyEpisodesMessage: String {
        if !normalizedSearchText.isEmpty {
            return "No episodes match \"\(normalizedSearchText)\""
        }
        if effectiveSubscribedPodcast != nil {
            return "No episodes available"
        }
        return "No playable episodes available"
    }

    /// Section header for the episode list. When `onAddSeasonToPlaylist` is
    /// supplied (true "Season N" sections on serial shows, with playlists
    /// enabled), a trailing "…" menu offers adding the whole season to a
    /// playlist. Sections without season identity pass `nil` and show no menu.
    ///
    /// When `onToggleCollapse` is supplied (true "Season N" sections), the title
    /// becomes a button that rolls the season's episodes up and down, so shows
    /// with many seasons stay navigable. Sections without season identity pass
    /// `nil` and stay permanently expanded.
    private func podcastEpisodeSectionHeader(
        title: String,
        itemCount: Int,
        isCollapsed: Bool = false,
        onToggleCollapse: (() -> Void)? = nil,
        onAddSeasonToPlaylist: (() -> Void)? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                let titleLabel = HStack(spacing: 0) {
                    if onToggleCollapse != nil {
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(MartianTheme.textSecondary)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                            .padding(.trailing, 8)
                    }

                    Text(title)
                        .font(MartianTheme.Typography.sectionTitle)
                        .foregroundColor(MartianTheme.textPrimary)

                    Text(" · \(itemCount)")
                        .font(.callout)
                        .foregroundColor(MartianTheme.textSecondary)
                }

                if let onToggleCollapse {
                    Button {
                        onToggleCollapse()
                    } label: {
                        titleLabel
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(title), \(itemCount) episodes")
                    .accessibilityHint(isCollapsed ? "Double tap to show episodes" : "Double tap to hide episodes")
                } else {
                    titleLabel
                }

                Spacer(minLength: 8)

                if let onAddSeasonToPlaylist {
                    Menu {
                        Button {
                            onAddSeasonToPlaylist()
                        } label: {
                            Label("Add Season to Playlist", systemImage: "text.badge.plus")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                            .foregroundColor(appAccent)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("\(title) actions")
                }
            }

            Rectangle()
                .fill(MartianTheme.separator)
                .frame(height: 0.5)
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.bottom, Self.sectionHeaderToContentSpacing)
        .frame(maxWidth: .infinity)
        .background(ScrollTitleSectionBackground())
        .listRowInsets(EdgeInsets())
        .textCase(nil)
    }

    @ViewBuilder
    private func subscribedEpisodeSectionsContent(for podcast: Podcast) -> some View {
        ForEach(subscribedEpisodeSections) { section in
            Section {
                ForEach(isCollapsed(section) ? [] : section.items) { episode in
                    if isPickerMode, let playlist = playlistTarget {
                        pickerEpisodeRow(episode: episode, playlist: playlist)
                            .onAppear { loadMoreSubscribedEpisodesIfNeeded(episode: episode, in: section.items) }
                    } else {
                        EpisodeRow(
                            episode: episode,
                            viewModel: podcastViewModel,
                            playerViewModel: playerViewModel,
                            presentationViewModel: presentationViewModel,
                            isSerial: isSerialShow,
                            onShowDetail: { playEpisode(for: $0, podcast: podcast) },
                            onAddToPlaylist: { addSource = .episode(episode) }
                        )
                        .martianStandardListRow()
                        .episodeRowActions(
                            episode: episode,
                            provider: podcastViewModel,
                            onAddToPlaylist: { addSource = .episode(episode) }
                        )
                        .onAppear { loadMoreSubscribedEpisodesIfNeeded(episode: episode, in: section.items) }
                    }
                }
            } header: {
                podcastEpisodeSectionHeader(
                    title: section.title,
                    itemCount: section.items.count,
                    isCollapsed: isCollapsed(section),
                    onToggleCollapse: collapseAction(for: section),
                    onAddSeasonToPlaylist: seasonAddAction(for: section, podcastTitle: podcast.title)
                )
                // A collapsed season hides the rows that normally drive
                // pagination, so its header takes over the trigger. Without
                // this, collapsing a season would stall loading of everything
                // below it, with no row left to re-trigger the next page.
                .onAppear {
                    if isCollapsed(section), let last = section.items.last {
                        loadMoreSubscribedEpisodesIfNeeded(episode: last, in: section.items)
                    }
                }
            }
        }
    }

    /// Whether a section's episodes are currently rolled up. Only true `.season`
    /// sections can collapse, so the single "Episodes" section on episodic shows
    /// (and on any search result) always reports `false`.
    private func isCollapsed<Item>(_ section: PodcastEpisodeSection<Item>) -> Bool {
        guard case .season = section.kind else { return false }
        return collapsedSectionIDs.contains(section.id)
    }

    /// Builds the collapse toggle for a section header, or `nil` when the section
    /// must stay expanded. Collapsing is offered only for true "Season N"
    /// sections — rolling up the lone "Episodes" section would hide the whole
    /// list with nothing left to orient the user.
    private func collapseAction<Item>(for section: PodcastEpisodeSection<Item>) -> (() -> Void)? {
        guard case .season = section.kind else { return nil }
        let id = section.id
        return {
            withAnimation(.easeInOut(duration: 0.2)) {
                if collapsedSectionIDs.contains(id) {
                    collapsedSectionIDs.remove(id)
                } else {
                    collapsedSectionIDs.insert(id)
                }
            }
        }
    }

    /// Builds the "Add Season to Playlist" action for a section header, or `nil`
    /// when the season menu should not appear: only true `.season` sections, only
    /// when playlists are enabled, and never inside the playlist picker (which has
    /// its own "Add All").
    private func seasonAddAction(
        for section: PodcastEpisodeSection<Episode>,
        podcastTitle: String?
    ) -> (() -> Void)? {
        guard FeatureFlags.playlistsEnabled, !isPickerMode,
              case .season = section.kind else {
            return nil
        }
        let showName = podcastTitle ?? "Show"
        let sheetTitle = "\(showName) — \(section.title)"
        let episodes = section.items
        return { addSource = .season(title: sheetTitle, episodes: episodes) }
    }

    @ViewBuilder
    private func previewEpisodeSectionsContent() -> some View {
        ForEach(previewEpisodeSections) { section in
            Section {
                ForEach(isCollapsed(section) ? [] : section.items) { episode in
                    if isPickerMode, let playlist = playlistTarget {
                        pickerPreviewEpisodeRow(episode: episode, playlist: playlist)
                            .onAppear { loadMorePreviewEpisodesIfNeeded(episode: episode, in: section.items) }
                    } else {
                        PreviewEpisodeRow(
                            episode: episode,
                            contextLabel: PodcastEpisodeOrdering.serialContextLabel(
                                for: episode,
                                showType: detailViewModel.previewShowType
                            ),
                            playerViewModel: playerViewModel,
                            playableId: detailViewModel.previewPlayablesById[episode.id]?.playableId,
                            onTap: { selectedPreviewEpisode = episode },
                            onPlay: { playEpisode(for: episode) }
                        )
                        .martianStandardListRow(artworkSize: 0)
                        .onAppear { loadMorePreviewEpisodesIfNeeded(episode: episode, in: section.items) }
                    }
                }
            } header: {
                podcastEpisodeSectionHeader(
                    title: section.title,
                    itemCount: section.items.count,
                    isCollapsed: isCollapsed(section),
                    onToggleCollapse: collapseAction(for: section)
                )
            }
        }
    }

    private func managementMenu(for podcast: Podcast) -> some View {
        Menu {
            Section("Podcast") {
                Button {
                    podcastViewModel.toggleFavoriteShow(podcast)
                } label: {
                    Label(
                        podcast.isFavorite ? "Unfavorite Show" : "Favorite Show",
                        systemImage: podcast.isFavorite ? "star.slash" : "star"
                    )
                }

                Button {
                    podcastViewModel.setAutoDownload(!podcast.autoDownload, for: podcast)
                } label: {
                    Label(
                        podcast.autoDownload ? "Disable Auto-download" : "Enable Auto-download",
                        systemImage: podcast.autoDownload ? "arrow.down.circle.fill" : "arrow.down.circle"
                    )
                }
                .disabled(!autoDownloadNewEpisodes)

                PinePodsSkipAdsMenuItem(podcast: podcast)
            }

            Section("Episodes") {
                Button {
                    downloadAllEpisodes()
                } label: {
                    Label("Download All", systemImage: "arrow.down.circle")
                }
                .disabled(!hasDownloadableEpisodes)

                Button {
                    podcastViewModel.markAllAsPlayed(for: podcast)
                } label: {
                    Label("Mark All Played", systemImage: "checkmark.circle")
                }
                .disabled(!hasUnplayedEpisodes)
            }
            Section("Playlist") {
                Button {
                    showNewPlaylistNameSheet = true
                } label: {
                    Label("New Playlist from Episodes…", systemImage: "text.badge.plus")
                }
                .accessibilityIdentifier("podcast.newPlaylistFromEpisodes")
            }
            Section {
                Button(role: .destructive) { showUnsubscribeConfirmation = true } label: {
                    Label("Unsubscribe", systemImage: "minus.circle")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Manage podcast")
        .accessibilityIdentifier("podcast.manage")
    }

    private func loadingRow() -> some View {
        HStack {
            Spacer()
            VStack(spacing: 12) {
                ProgressView()
                    .scaleEffect(1.2)
                Text("Loading episodes...")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
            }
            Spacer()
        }
        .frame(height: 120)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func errorRow(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 32))
                .foregroundColor(MartianTheme.textSecondary)
            Text(message)
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
                .multilineTextAlignment(.center)
            Button {
                Task { await detailViewModel.reloadFeed() }
            } label: {
                HStack {
                    Image(systemName: "arrow.clockwise")
                    Text("Retry").fontWeight(.semibold)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .background(appAccent)
                .foregroundColor(.white)
                .cornerRadius(10)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func emptyEpisodesRow(message: String) -> some View {
        Text(message)
            .font(MartianTheme.Typography.rowMeta)
            .foregroundColor(MartianTheme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 24)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func filterPreviewEpisodes(_ episodes: [PreviewEpisode]) -> [PreviewEpisode] {
        guard !normalizedSearchText.isEmpty else { return episodes }
        return episodes.filter { episode in
            episode.title.localizedCaseInsensitiveContains(normalizedSearchText) ||
            (episode.description?.localizedCaseInsensitiveContains(normalizedSearchText) ?? false)
        }
    }

    /// Search results are a complete database result set, not a page of the
    /// browse list, so scrolling them must not append the next browse page.
    private func loadMoreSubscribedEpisodesIfNeeded(episode: Episode, in items: [Episode]) {
        guard normalizedSearchText.isEmpty else { return }
        if let index = items.firstIndex(of: episode) {
            podcastViewModel.loadMoreEpisodesIfNeeded(currentIndex: index)
        }
    }

    private func loadMorePreviewEpisodesIfNeeded(episode: PreviewEpisode, in items: [PreviewEpisode]) {
        if let index = items.firstIndex(where: { $0.id == episode.id }) {
            detailViewModel.loadMorePreviewEpisodesIfNeeded(currentIndex: index)
        }
    }

    /// Doesn't consider in-flight downloads (reading them here would make this screen
    /// observe the download manager); `downloadAllEpisodes` skips those at tap time.
    private var hasDownloadableEpisodes: Bool {
        podcastViewModel.episodes.contains { !isDownloaded($0) }
    }

    private var hasUnplayedEpisodes: Bool {
        podcastViewModel.episodes.contains { !$0.isPlayed }
    }

    private func refreshContent() async {
        if let podcast = effectiveSubscribedPodcast {
            await podcastViewModel.refreshPodcast(podcast)
        } else {
            await detailViewModel.reloadFeed()
        }
    }

    private func loadSubscribedEpisodesIfNeeded() {
        guard let podcast = effectiveSubscribedPodcast else { return }
        podcastViewModel.loadEpisodes(for: podcast)
        recomputeIsSerial()
    }

    private func recomputeIsSerial() {
        guard let podcast = effectiveSubscribedPodcast else {
            isSerialShow = false
            return
        }
        let interval = PerformanceLogger.shared.beginInterval("PodcastEpisodeOrdering.isSerial")
        isSerialShow = PodcastEpisodeOrdering.isSerialUsingStore(podcast: podcast)
        PerformanceLogger.shared.endInterval(interval, result: "serial=\(isSerialShow)", items: 1, budgetMs: 5)
    }

    private func playEpisode(for episode: Episode, podcast: Podcast) {
        presentationViewModel.showEpisodePreview(episode)
    }

    private func playEpisode(for episode: PreviewEpisode) {
        guard let playable = detailViewModel.previewPlayablesById[episode.id] else { return }
        guard !playerViewModel.isLoading else { return }
        presentationViewModel.presentFullScreenPlayer()
        playerViewModel.loadFreshAndPlay(playable)
    }

    private func downloadAllEpisodes() {
        var failures: [String] = []

        for episode in podcastViewModel.episodes where !isDownloaded(episode) && !isDownloading(episode) {
            do {
                try PodcastDownloadManager.shared.downloadEpisode(episode)
            } catch {
                let title = episode.title ?? "Unknown Episode"
                failures.append("\(title): \(error.localizedDescription)")
            }
        }

        if !failures.isEmpty {
            downloadErrorMessage = failures.joined(separator: "\n")
            showDownloadError = true
        }
    }

    private func isDownloaded(_ episode: Episode) -> Bool {
        episode.localFileURL != nil
    }

    private func isDownloading(_ episode: Episode) -> Bool {
        guard let id = episode.id else { return false }
        return PodcastDownloadManager.shared.activeDownloads[id] != nil
    }

    // MARK: - Picker Mode Rows

    private func pickerEpisodeRow(episode: Episode, playlist: Playlist) -> some View {
        PodcastPickerEpisodeRow(
            episode: episode,
            isSerial: isSerialShow,
            isIncluded: { playlistViewModel.contains(.episode(episode), in: playlist) },
            onToggle: { playlistViewModel.toggle(.episode(episode), in: playlist) }
        )
        .martianStandardListRow()
    }

    private func pickerPreviewEpisodeRow(episode: PreviewEpisode, playlist: Playlist) -> some View {
        Button {
            Task { await addPreviewEpisode(episode, to: playlist) }
        } label: {
            HStack(spacing: MartianTheme.Layout.rowContentSpacing) {
                RoundedRectangle(cornerRadius: MartianTheme.Layout.rowArtworkCornerRadius, style: .continuous)
                    .fill(MartianTheme.Fill.picker)
                    .frame(width: MartianTheme.Layout.rowArtworkSize, height: MartianTheme.Layout.rowArtworkSize)
                    .overlay {
                        Image(systemName: "waveform")
                            .foregroundColor(MartianTheme.textSecondary)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text(episode.title)
                        .font(MartianTheme.Typography.rowTitle)
                        .foregroundColor(MartianTheme.textPrimary)
                        .lineLimit(2)
                    if let contextLabel = PodcastEpisodeOrdering.serialContextLabel(
                        for: episode,
                        showType: detailViewModel.previewShowType
                    ) {
                        Text(contextLabel)
                            .font(MartianTheme.Typography.rowMeta)
                            .foregroundColor(MartianTheme.textSecondary)
                    }
                }

                Spacer()

                if addingPreviewEpisodeID == episode.id {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text("Subscribe to Add")
                        .font(MartianTheme.Typography.chip)
                        .foregroundColor(MartianTheme.textSecondary)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(addingPreviewEpisodeID != nil)
        .martianRowSurface()
        .martianStandardListRow()
    }

    /// Handles tapping a not-yet-subscribed (preview) episode in playlist-picker mode.
    /// Subscribes to the show, then adds the now-real episode (matched by enclosure URL)
    /// to the target playlist. Any subscribe failure surfaces via `detailViewModel.errorMessage`.
    private func addPreviewEpisode(_ preview: PreviewEpisode, to playlist: Playlist) async {
        guard addingPreviewEpisodeID == nil else { return }
        addingPreviewEpisodeID = preview.id
        defer { addingPreviewEpisodeID = nil }

        guard let podcast = await detailViewModel.subscribe() else {
            // subscribe() sets detailViewModel.errorMessage on failure, which drives the alert.
            return
        }

        guard let enclosure = preview.enclosureURL,
              let match = (podcast.episodes as? Set<Episode>)?
                .first(where: { $0.enclosureURL == enclosure }) else {
            detailViewModel.errorMessage = "Couldn't find that episode after subscribing. It has been added to your library — try adding it again."
            return
        }

        if !playlistViewModel.contains(.episode(match), in: playlist) {
            playlistViewModel.toggle(.episode(match), in: playlist)
        }
    }
}

// MARK: - New playlist from this show's episodes

/// Opened from the show's "..." menu after naming a new playlist: the same show in
/// playlist-picker mode, so each tap adds or removes an episode. "Done" closes it.
private struct NewPlaylistEpisodePicker: View {
    let podcast: Podcast
    let playlist: Playlist
    @ObservedObject var podcastViewModel: PodcastViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            PodcastDetailView(
                source: .subscribed(podcast),
                podcastViewModel: podcastViewModel,
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel,
                playlistTarget: playlist
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("podcast.newPlaylistPicker.done")
                }
            }
        }
    }
}

// MARK: - Lazy playlist view model

/// Defers `PlaylistViewModel` creation (synchronous fetch, smart-playlist index rebuild,
/// observers, timer) until playlist UI is first used, and forwards its changes so views
/// observing this holder still refresh once it exists.
@MainActor
private final class LazyPlaylistViewModel: ObservableObject {
    private(set) var existing: PlaylistViewModel?
    private var forwarder: AnyCancellable?

    var viewModel: PlaylistViewModel {
        if let existing { return existing }
        let created = PlaylistViewModel()
        forwarder = created.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        existing = created
        return created
    }
}

// MARK: - Header

struct PodcastDetailHeader: View {

    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    let title: String
    let author: String
    let description: String
    let artworkData: Data?
    let artworkURL: String?
    let cacheKey: String
    var isFavorite: Bool = false
    var showSubscribeCTA: Bool = false
    var isSubscribing: Bool = false
    var onSubscribe: (() -> Void)? = nil

    @State private var showFullDescription = false

    var body: some View {
        VStack(spacing: 10) {
            // Top row: artwork left, title/author/subscribe right
            headerLayout {
                artworkView
                    .frame(width: 88, height: 88)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(alignment: .topTrailing) {
                        if isFavorite {
                            FavoritePodcastBadge()
                                .padding(7)
                        }
                    }

                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.title3.weight(.bold))
                        .lineLimit(3)
                        .foregroundColor(MartianTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)

                    if !author.isEmpty {
                        Text(author)
                            .font(.callout)
                            .foregroundColor(MartianTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if showSubscribeCTA {
                        Button { onSubscribe?() } label: {
                            HStack(spacing: 6) {
                                if isSubscribing { ProgressView() }
                                else { Image(systemName: "plus") }
                                Text(isSubscribing ? "Subscribing…" : "Subscribe")
                            }
                            .font(.subheadline.weight(.semibold))
                            .frame(minHeight: 32)
                        }
                        .buttonStyle(.martianPrimary)
                        .tint(appAccent)
                        .disabled(isSubscribing)
                        .accessibilityIdentifier("podcast.subscribe")
                    }
                }

                Spacer(minLength: 0)
            }

            // Description below, full width
            if !description.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(description.strippingHTMLTags())
                        .font(.subheadline)
                        .foregroundColor(MartianTheme.textSecondary)
                        .lineLimit(showFullDescription || dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .multilineTextAlignment(.leading)

                    if description.count > 120 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showFullDescription.toggle()
                            }
                        } label: {
                            Text(showFullDescription ? "Show Less" : "Show More")
                                .font(MartianTheme.Typography.chip)
                                .foregroundColor(appAccent)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var headerLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
    }

    @ViewBuilder
    private var artworkView: some View {
        if let image = ArtworkCache.shared.image(for: cacheKey, data: artworkData) {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else if let urlString = artworkURL, let url = URL(string: urlString) {
            CachedAsyncImage(url: url, maxPixelSize: MartianTheme.Layout.artworkPixelSize(points: 88, scale: displayScale)) { image in
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } placeholder: { failed in
                artworkPlaceholder
                    .overlay { if !failed { ProgressView().tint(MartianTheme.textSecondary) } }
            }
        } else {
            artworkPlaceholder
        }
    }

    private var artworkPlaceholder: some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(appAccent.opacity(0.3))
            .overlay(
                Image(systemName: "mic.fill")
                    .font(.system(size: 36))
                    .foregroundColor(appAccent)
            )
    }
}

// MARK: - Preview Episode Row

private struct PreviewEpisodeRow: View {
    let episode: PreviewEpisode
    let contextLabel: String?
    let playerViewModel: PlayerViewModel
    let playableId: UUID?
    let onTap: () -> Void
    let onPlay: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onTap) {
                PodcastEpisodeRowContent(
                    title: episode.title,
                    contextLabel: contextLabel,
                    description: nil,
                    pubDate: episode.pubDate,
                    duration: episode.duration
                )
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([episode.title, contextLabel].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint("Opens details")
            NowPlayingRowMarker(playerViewModel: playerViewModel, playableId: playableId)
        }
        .martianRowSurface()
        .contextMenu { menuItems }
        .accessibilityActions { menuItems }
    }

    @ViewBuilder private var menuItems: some View {
        RowPlayMenuButton(playerViewModel: playerViewModel, playableId: playableId,
                          hasProgress: false, onPlay: onPlay)
        Button("Details", systemImage: "info.circle", action: onTap)
    }
}

private struct DiscoveryEpisodeDetails: View {
    let episode: PreviewEpisode
    let podcastTitle: String
    let artworkData: Data?
    let artworkURL: String?
    let episodeArtworkURL: String?
    let onPlay: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var appAccent

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    PodcastArtworkThumbnail(cacheKey: episode.id, artworkData: artworkData,
                                            artworkURL: artworkURL, episodeArtworkURL: episodeArtworkURL,
                                            size: 140, cornerRadius: 12)
                    Text(episode.title)
                        .font(.title2.bold())
                        .fixedSize(horizontal: false, vertical: true)
                    Text(podcastTitle).foregroundStyle(.secondary)
                    Button(action: onPlay) { Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity, minHeight: 44) }
                        .buttonStyle(.martianPrimary)
                    Label("Streams on iPhone", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if let notes = episode.description, !notes.isEmpty {
                        Text("Show Notes").font(.title3.bold())
                        Text(notes.strippingHTMLTags()).textSelection(.enabled)
                    }
                }
                .padding(20)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(MartianTheme.background)
            .navigationTitle("Episode Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(appAccent)
        .presentationDetents([.large])
    }
}

private struct PodcastPickerEpisodeRow: View {
    let episode: Episode
    let isSerial: Bool
    let isIncluded: () -> Bool
    let onToggle: () -> Void
    @State private var snapshot = EpisodePresentationSnapshot()
    @State private var included = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button {
            onToggle()
            included = isIncluded()
        } label: {
            HStack(spacing: MartianTheme.Layout.rowContentSpacing) {
                PodcastArtworkThumbnail(cacheKey: snapshot.artworkCacheKey,
                                        artworkData: snapshot.artworkData, artworkURL: snapshot.artworkURL,
                                        episodeArtworkURL: snapshot.episodeArtworkURL,
                                        size: MartianTheme.Layout.rowArtworkSize,
                                        cornerRadius: MartianTheme.Layout.rowArtworkCornerRadius)
                    .adSkipBadge(episodeID: snapshot.id)
                VStack(alignment: .leading, spacing: 4) {
                    Text(snapshot.title)
                        .font(MartianTheme.Typography.listRowTitle)
                        .foregroundStyle(MartianTheme.textPrimary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let context = snapshot.contextLabel {
                        Text(context).font(MartianTheme.Typography.listRowMeta).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: included ? "checkmark" : "plus")
            }
        }
        .buttonStyle(.plain)
        .martianRowSurface()
        .accessibilityValue(included ? "In playlist" : "Add to playlist")
        .onAppear {
            snapshot = .capture(episode, isSerial: isSerial)
            included = isIncluded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave)) { _ in
            included = isIncluded()
        }
    }
}
