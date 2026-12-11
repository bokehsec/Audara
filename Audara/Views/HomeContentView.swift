//
//  HomeContentView.swift
//  Audara
//
//  Home feed: Continue Listening + On Deck (no tabs)
//

import SwiftUI
import CoreData

struct HomeContentView: View {
    private static let titleToFeedSpacing: CGFloat = 8
    private static let sectionHeaderToContentSpacing: CGFloat = 12

    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    @Environment(\.adaptiveLayoutMode) private var layoutMode
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var homeViewModel: HomeViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    @ObservedObject var podcastViewModel: PodcastViewModel
    var playlistViewModel: PlaylistViewModel
    var onImportAudiobook: () -> Void
    var onDiscoverPodcasts: () -> Void
    @State private var selectedAudiobook: Audiobook?
    @State private var resumingID: UUID?
    @State private var searchText = ""
    @State private var onDeckEditMode: EditMode = .inactive
    @State private var isContinueListeningRemovalMode = false
    /// Width available to Home, used to decide whether its sections fit side by side.
    @State private var availableWidth: CGFloat = 0

    var body: some View {
        ZStack {
            MartianTheme.backgroundGradient
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerRow

                if homeViewModel.isEmpty {
                    emptyState
                        .padding(.top, 36)
                    Spacer(minLength: 0)
                } else if isSearching {
                    searchResultsContent
                } else if hasFeedSections {
                    homeFeed
                } else {
                    emptyFeedScrollView
                }
            }
            .martianReadableContent(maximumWidth: usesTwoColumns
                ? HomeColumnLayout.twoColumnMaximumWidth
                : MartianTheme.Layout.readableContentWidth)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .sheet(item: $selectedAudiobook) { book in
            AudiobookDetailView(audiobook: book, playerViewModel: playerViewModel, presentationViewModel: presentationViewModel)
        }
        .toolbar(.hidden, for: .navigationBar)
        .screenLoadTiming("home", isReady: homeViewModel.isLoaded)
        .onAppear {
            homeViewModel.scheduleLoadAll(debounce: 0)
        }
        .onChange(of: presentationViewModel.showFullScreenPlayer) { _, isPresented in
            if !isPresented {
                homeViewModel.scheduleLoadAll()
            }
        }
        .onChange(of: searchText) { _, newValue in
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onDeckEditMode = .inactive
                isContinueListeningRemovalMode = false
            }
        }
        .onChange(of: currentFilteredContinueListeningItems.map(\.id)) { _, ids in
            if ids.isEmpty {
                isContinueListeningRemovalMode = false
            }
        }
    }

    private var hasFeedSections: Bool {
        !homeViewModel.listeningRows.isEmpty || hasOnDeckRowsToShow
    }

    /// On Deck and other podcast-driven Home sections are shown only when
    /// podcasts are enabled and at least one subscription exists.
    private var showPodcastSections: Bool {
        FeatureFlags.podcastsEnabled && homeViewModel.hasPodcasts
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var currentFilteredContinueListeningItems: [HomeListeningSnapshot] {
        filtered(homeViewModel.listeningRows)
    }

    private var currentFilteredOnDeckItems: [HomeListeningSnapshot] {
        filtered(homeViewModel.onDeckRows.filter { row in
            // The suggestion is hidden while that very item is loaded in the player.
            row.nextInPlaylistName == nil || row.id != playerViewModel.currentPlayable?.playableId
        })
    }

    private var hasOnDeckRowsToShow: Bool {
        showPodcastSections || homeViewModel.hasNextSuggestion
    }

    private func filtered(_ rows: [HomeListeningSnapshot]) -> [HomeListeningSnapshot] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows }
        return rows.filter { $0.title.localizedCaseInsensitiveContains(query) || $0.author.localizedCaseInsensitiveContains(query) }
    }

    private var hasFilteredHomeResults: Bool {
        !currentFilteredContinueListeningItems.isEmpty || !currentFilteredOnDeckItems.isEmpty
    }

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Audara")
                    .font(MartianTheme.Typography.pageTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Spacer()

                NavigationLink(destination: SettingsView()) {
                    LibraryHeaderActionIcon(
                        systemImage: "gearshape",
                        tint: MartianTheme.textSecondary
                    )
                }
                .accessibilityLabel("Settings")
                .accessibilityHint("Opens app settings")
            }

            PageSearchBar(
                placeholder: "Search home",
                text: $searchText
            )
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.top, MartianTheme.Layout.topInset(for: screenClass))
        .padding(.bottom, Self.titleToFeedSpacing)
    }

    /// Wide iPad windows place Continue Listening beside On Deck when both stay readable
    /// at the current text size. Search results keep the single list.
    private var usesTwoColumns: Bool {
        !isSearching && HomeColumnLayout.usesTwoColumns(
            layout: layoutMode,
            availableWidth: availableWidth - 2 * MartianTheme.Layout.contentHorizontal(for: screenClass),
            dynamicTypeSize: dynamicTypeSize,
            hasContinueListening: !currentFilteredContinueListeningItems.isEmpty,
            hasOnDeck: hasOnDeckRowsToShow
        )
    }

    private var showsOnDeckSection: Bool {
        isSearching ? !currentFilteredOnDeckItems.isEmpty : hasOnDeckRowsToShow
    }

    private func homeFeedList<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        List { content() }
            .environment(\.defaultMinListHeaderHeight, 0)
            .martianListScaffold()
            .modifier(HomeBottomEdgeLegibility())
            .refreshable {
                homeViewModel.scheduleLoadAll(debounce: 0)
                if FeatureFlags.podcastsEnabled {
                    await podcastViewModel.refreshAll()
                }
            }
    }

    private var homeFeed: some View {
        ZStack(alignment: .topLeading) {
            Group {
                if usesTwoColumns {
                    HStack(alignment: .top, spacing: HomeColumnLayout.columnSpacing) {
                        homeFeedList { continueListeningSection }
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("home.column.continueListening")
                        homeFeedList {
                            onDeckSection
                                .allowsHitTesting(!isContinueListeningRemovalMode)
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("home.column.onDeck")
                    }
                } else {
                    homeFeedList {
                        if !currentFilteredContinueListeningItems.isEmpty {
                            continueListeningSection
                        }

                        if showsOnDeckSection {
                            onDeckSection
                                .allowsHitTesting(!isContinueListeningRemovalMode)
                        }
                    }
                }
            }
            .zIndex(2)

            if isContinueListeningRemovalMode {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation {
                            isContinueListeningRemovalMode = false
                        }
                    }
                    .zIndex(1)
            }
        }
    }

    private var onDeckSection: some View {
        Section {
            if currentFilteredOnDeckItems.isEmpty {
                onDeckEmptyStateRow
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(currentFilteredOnDeckItems) { item in
                    listeningRow(item, isOnDeck: true)
                }
            }
        } header: {
            onDeckSectionHeader
        }
    }

    private var emptyFeedScrollView: some View {
        ScrollView {
            Color.clear.frame(height: 1)
        }
        .background(MartianTheme.backgroundGradient.ignoresSafeArea())
        .martianMiniPlayerClearance()
        .refreshable {
            homeViewModel.scheduleLoadAll(debounce: 0)
            if FeatureFlags.podcastsEnabled {
                await podcastViewModel.refreshAll()
            }
        }
    }

    @ViewBuilder
    private var searchResultsContent: some View {
        if hasFilteredHomeResults {
            homeFeed
        } else {
            PageSearchEmptyState(
                query: searchText,
                message: FeatureFlags.podcastsEnabled
                    ? "Try an audiobook title, episode title, or podcast name."
                    : "Try an audiobook title or author."
            )
        }
    }

    // MARK: - Empty State (First Launch)

    private var emptyState: some View {
        VStack(spacing: MartianTheme.Layout.sectionGap(for: screenClass)) {
            EmptyStateHeading(
                title: "Welcome to Audara",
                subtitle: FeatureFlags.podcastsEnabled
                    ? "Choose how you'd like to start listening."
                    : "Import your audiobooks to start listening."
            )

            VStack(spacing: MartianTheme.Layout.sectionInnerGap(for: screenClass)) {
                EmptyStateChoiceCard(
                    icon: "book.closed.fill",
                    title: "Import Audiobook",
                    subtitle: "Add your own audiobook files",
                    accent: appAccent,
                    action: onImportAudiobook
                )
                if FeatureFlags.podcastsEnabled {
                    EmptyStateChoiceCard(
                        icon: "safari.fill",
                        title: "Discover Podcasts",
                        subtitle: "Browse and follow podcasts",
                        accent: appAccent,
                        action: onDiscoverPodcasts
                    )
                }
            }
        }
        .frame(maxWidth: 560)
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .frame(maxWidth: .infinity)
    }

    // MARK: - Continue Listening Section

    private var continueListeningSection: some View {
        Section {
            ForEach(Array(currentFilteredContinueListeningItems.enumerated()), id: \.element.id) { index, item in
                listeningRow(item, prominent: index == 0 && !isSearching)
            }
        } header: {
            continueListeningSectionHeader
        }
    }

    private func listeningRow(_ item: HomeListeningSnapshot, prominent: Bool = false, isOnDeck: Bool = false) -> some View {
        HomeListeningRow(
            item: item,
            playerViewModel: item.id == playerViewModel.currentPlayable?.playableId ? playerViewModel : nil,
            prominent: prominent,
            isPreparing: resumingID == item.id,
            isRemovalMode: isContinueListeningRemovalMode && !isOnDeck,
            onDetails: { showDetails(item) },
            onResume: { resume(item) },
            onRemove: { remove(item, isOnDeck: isOnDeck) },
            onMarkPlayed: {
                guard let playable = homeViewModel.playable(for: item) else { return }
                if let episode = playable as? Episode, item.isPlayed { homeViewModel.markUnplayed(episode) }
                else { homeViewModel.markItemAsPlayed(playable) }
            },
            onAddToPlaylist: {
                guard let playable = homeViewModel.playable(for: item) else { return }
                if let episode = playable as? Episode { playlistViewModel.addSource = .episode(episode) }
            },
            onDownload: { action in
                guard let episode = homeViewModel.playable(for: item) as? Episode else { return }
                action.perform(on: episode)
            }
        )
        .equatable()
        .martianStandardListRow(artworkSize: prominent ? HomeListeningRow.prominentArtworkSize : MartianTheme.Layout.rowArtworkSize)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Remove", systemImage: "minus.circle") { remove(item, isOnDeck: isOnDeck) }
                .tint(MartianTheme.textSecondary)
            Button(item.isPlayed ? "Mark Unplayed" : "Mark Played", systemImage: "checkmark.circle") {
                guard let playable = homeViewModel.playable(for: item) else { return }
                if let episode = playable as? Episode, item.isPlayed { homeViewModel.markUnplayed(episode) }
                else { homeViewModel.markItemAsPlayed(playable) }
            }
            .tint(MartianTheme.statusSuccess)
        }
    }

    private func showDetails(_ row: HomeListeningSnapshot) {
        guard let item = homeViewModel.playable(for: row) else { return }
        if let episode = item as? Episode { presentationViewModel.showEpisodePreview(episode) }
        else if let book = item as? Audiobook { selectedAudiobook = book }
    }

    private func resume(_ row: HomeListeningSnapshot) {
        if playerViewModel.currentPlayable?.playableId == row.id, playerViewModel.isPlaying {
            playerViewModel.pause()
            return
        }
        guard resumingID == nil, !playerViewModel.isLoading,
              let item = homeViewModel.playable(for: row) else { return }
        resumingID = row.id
        Task { @MainActor in
            defer { resumingID = nil }
            if playerViewModel.currentPlayable?.playableId != row.id {
                guard await playerViewModel.loadFresh(item) else { return }
            }
            guard playerViewModel.currentPlayable?.playableId == row.id else { return }
            if !playerViewModel.isPlaying { playerViewModel.play() }
            presentationViewModel.presentFullScreenPlayer()
        }
    }

    private func remove(_ row: HomeListeningSnapshot, isOnDeck: Bool) {
        if row.nextInPlaylistName != nil {
            homeViewModel.clearNextSuggestion()
            return
        }
        guard let item = homeViewModel.playable(for: row) else { return }
        if isOnDeck, let episode = item as? Episode { homeViewModel.removeOnDeckEpisode(episode) }
        else { homeViewModel.removeFromContinueListening(item) }
    }

    private var continueListeningSectionHeader: some View {
        ListeningCarouselSectionHeader(title: "Continue Listening", systemImage: "") {
            Button {
                withAnimation {
                    isContinueListeningRemovalMode.toggle()
                }
            } label: {
                Image(systemName: isContinueListeningRemovalMode ? "checkmark.circle.fill" : "minus.circle")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(isContinueListeningRemovalMode ? appAccent : MartianTheme.textSecondary)
                    .frame(width: 36, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isContinueListeningRemovalMode ? "Done editing Continue Listening" : "Edit Continue Listening")
        }
    }

    private var onDeckSectionHeader: some View {
        HStack(spacing: 6) {
            MartianSymbolIcon(systemName: "rectangle.stack", role: .sectionHeader, tint: appAccent)
            Text("On Deck")
                .font(MartianTheme.Typography.sectionTitle)
                .foregroundColor(MartianTheme.textPrimary)
            Spacer()
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.top, 0)
        .padding(.bottom, Self.sectionHeaderToContentSpacing)
        .frame(maxWidth: .infinity)
        .background(ScrollTitleSectionBackground())
        .listRowInsets(EdgeInsets())
        .textCase(nil)
    }

    private var onDeckEmptyStateRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(homeViewModel.hasOnDeckPodcasts ? "You're all caught up." : "Nothing is on deck.")
                .font(MartianTheme.Typography.rowTitle)
                .foregroundColor(MartianTheme.textPrimary)

            Text(
                homeViewModel.hasOnDeckPodcasts
                    ? "New episodes from your included podcasts will appear here."
                    : "Turn On Deck back on for one or more podcasts to fill this list."
            )
            .font(MartianTheme.Typography.rowMeta)
            .foregroundColor(MartianTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .martianRowSurface()
    }

}

// MARK: - Empty-State Choice Card

/// A tappable "pick your path" card for the first-launch empty state.
/// Icon + title + one-line description, equal-weight with its siblings.
/// Shared across Home, Audiobooks, and Podcasts empty states for a consistent look.
struct EmptyStateChoiceCard: View {
    let icon: String
    let title: String
    let subtitle: String
    let accent: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundColor(accent)
                    .frame(width: 48, height: 48)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(accent.opacity(0.14))
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundColor(MartianTheme.textPrimary)
                    Text(subtitle)
                        .font(MartianTheme.Typography.rowMeta)
                        .foregroundColor(MartianTheme.textSecondary)
                }

                Spacer(minLength: 0)

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(MartianTheme.textSecondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(MartianTheme.Fill.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(MartianTheme.separator, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Empty-State Layout

/// Title + subtitle heading shared by the first-launch empty states so Home,
/// Audiobooks, and Podcasts read as one consistent design.
struct EmptyStateHeading: View {
    @Environment(\.screenClass) private var screenClass
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: MartianTheme.Layout.sectionInnerGap(for: screenClass)) {
            Text(title)
                .font(MartianTheme.Typography.pageTitle)
                .foregroundColor(MartianTheme.textPrimary)
                .minimumScaleFactor(0.8)
                .multilineTextAlignment(.center)
            Text(subtitle)
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
    }
}

/// On iOS 26 the mini player is the tab bar's glass accessory, and the scaffold's own
/// bottom fade is off (no custom clearance). Without it, Home rows read through the
/// glass mini player and tab bar. A hard scroll edge gives the bottom bars an opaque
/// backing so rows scroll out of sight underneath them instead.
private struct HomeBottomEdgeLegibility: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            // The default top edge effect darkens the pinned "On Deck" header in light mode
            // (black band, white text); the header draws its own adaptive backdrop instead.
            content.scrollEdgeEffectStyle(.hard, for: .bottom).scrollEdgeEffectHidden(true, for: .top)
        } else {
            content
        }
    }
}
