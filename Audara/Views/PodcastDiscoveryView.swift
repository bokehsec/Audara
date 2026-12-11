//
//  PodcastDiscoveryView.swift
//  Audara
//
//  Created on 2026-02-07.
//
//  Podcast discovery UI with search, trending, and one-tap subscribe
//

import SwiftUI
import CoreData

// MARK: - Navigation Route

enum DiscoveryRoute: Hashable {
    case topCharts
    case allCategories
    case category(PodcastCategory)
}

// MARK: - View

struct PodcastDiscoveryView: View {
    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private static let firstSectionTopSpacing: CGFloat = 12
    private static let mainFeedHeaderScrollTarget = "discoverMainFeedHeader"

    @ObservedObject private var viewModel: PodcastDiscoveryViewModel
    private let podcastViewModel: PodcastViewModel
    private let playerViewModel: PlayerViewModel
    private let presentationViewModel: PlayerPresentationViewModel
    @State private var scrollToBrowseCategoryRequest = 0

    init(
        viewModel: PodcastDiscoveryViewModel,
        podcastViewModel: PodcastViewModel,
        playerViewModel: PlayerViewModel,
        presentationViewModel: PlayerPresentationViewModel
    ) {
        self.viewModel = viewModel
        self.podcastViewModel = podcastViewModel
        self.playerViewModel = playerViewModel
        self.presentationViewModel = presentationViewModel
    }

    var body: some View {
        ZStack {
            MartianTheme.backgroundGradient
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerRow

                Group {
                    if isSearching {
                        searchContent
                    } else {
                        browseContent
                    }
                }
            }
            .martianReadableContent()
        }
        .alert("Error", isPresented: $viewModel.showError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(viewModel.errorMessage ?? "An unknown error occurred")
        }
        .screenLoadTiming(
            "discover",
            isReady: !viewModel.topChartPodcasts.isEmpty || !viewModel.trendingPodcasts.isEmpty || viewModel.showError
        )
        .task {
            await viewModel.loadBrowseContent()
        }
    }

    private var isSearching: Bool {
        !viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayHeaderTitle: String {
        "Discover"
    }

    private var topChartsTitle: String {
        "Top 25 in \(viewModel.userCountryName)"
    }

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(displayHeaderTitle)
                    .font(MartianTheme.Typography.pageTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)

                Spacer()

                if viewModel.snapshotIsStale {
                    Text("Pull to refresh")
                        .font(MartianTheme.Typography.rowDescription)
                        .foregroundColor(MartianTheme.textSecondary)
                        .transition(.opacity)
                }
            }

            searchBar
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.top, MartianTheme.Layout.topInset(for: screenClass))
        .padding(.bottom, ScrollTitleHeaderLayout.titleBottomSpacing)
    }

    private var searchBar: some View {
        PageSearchBar(
            placeholder: "Search podcasts by name",
            text: $viewModel.searchText
        )
    }

    // MARK: - Search Content

    @ViewBuilder
    private var searchContent: some View {
        if viewModel.isLoading && viewModel.searchResults.isEmpty {
            loadingView
        } else if let error = viewModel.errorMessage, viewModel.searchResults.isEmpty {
            errorView(message: error)
        } else if viewModel.searchResults.isEmpty {
            emptySearchView(query: viewModel.searchText)
        } else {
            List {
                ForEach(viewModel.searchResults) { podcast in
                    DiscoveryRow(
                        podcast: podcast,
                        isSubscribed: viewModel.isSubscribed(podcast),
                        isFavorite: viewModel.isFavorite(podcast),
                        isSubscribing: viewModel.isSubscribing(podcast),
                        onSubscribe: { Task { await viewModel.subscribe(to: podcast) } }
                    )
                    // The link sits behind the row so the row sets the margins (no system chevron inset).
                    .background { NavigationLink(value: podcast) { EmptyView() }.opacity(0) }
                    .martianStandardListRow()
                }
            }
            .martianListScaffold()
        }
    }

    // MARK: - Browse Content

    private var browseContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        topChartsSection
                            .padding(.bottom, MartianTheme.Layout.sectionGap(for: screenClass))
                    } header: {
                        topLevelSectionHeader(
                            title: topChartsTitle,
                            systemImage: "chart.bar",
                            topPadding: firstSectionTopPadding
                        ) {
                            NavigationLink(value: DiscoveryRoute.topCharts) {
                                Text("See all")
                                    .font(MartianTheme.Typography.chip)
                                    .foregroundColor(appAccent)
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, MartianTheme.Layout.contentHorizontal(for: screenClass))
                        }
                    }

                    Section {
                        mainFeedSection
                    } header: {
                        browseByCategoryHeader
                    }
                }
            }
            .onChange(of: scrollToBrowseCategoryRequest) { _, _ in
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(.easeInOut(duration: 0.22)) {
                        proxy.scrollTo(Self.mainFeedHeaderScrollTarget, anchor: .top)
                    }
                }
            }
            .background(MartianTheme.backgroundGradient.ignoresSafeArea())
            .refreshable {
                await viewModel.reloadBrowseContent()
            }
            .martianMiniPlayerClearance()
        }
    }

    // MARK: - Top Charts

    @ViewBuilder
    private var topChartsSection: some View {
        if viewModel.isLoadingTopCharts && viewModel.topChartPodcasts.isEmpty {
            sectionLoader
        } else if viewModel.topChartPodcasts.isEmpty {
            NavigationLink(value: DiscoveryRoute.topCharts) {
                DiscoveryNavigationRow(
                    title: topChartsTitle,
                    subtitle: "Browse the chart in a ranked list.",
                    systemImage: "chart.bar"
                )
            }
            .buttonStyle(.plain)
        } else {
            if dynamicTypeSize.isAccessibilitySize {
                LazyVStack(spacing: MartianTheme.Layout.listCardGap) {
                    ForEach(Array(viewModel.topChartPodcasts.prefix(12).enumerated()), id: \.element.id) { index, podcast in
                        NavigationLink(value: podcast) {
                            TopChartRow(rank: index + 1, podcast: podcast,
                                        isSubscribed: viewModel.isSubscribed(podcast),
                                        isFavorite: viewModel.isFavorite(podcast),
                                        isSubscribing: viewModel.isSubscribing(podcast),
                                        onSubscribe: { Task { await viewModel.subscribe(to: podcast) } })
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: MartianTheme.Layout.carouselGap) {
                    ForEach(Array(viewModel.topChartPodcasts.prefix(12).enumerated()), id: \.element.id) { index, podcast in
                        NavigationLink(value: podcast) {
                            TopChartsCarouselCard(
                                rank: index + 1,
                                podcast: podcast,
                                isSubscribed: viewModel.isSubscribed(podcast),
                                isFavorite: viewModel.isFavorite(podcast),
                                isSubscribing: viewModel.isSubscribing(podcast),
                                onSubscribe: { Task { await viewModel.subscribe(to: podcast) } }
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
            }
            .accessibilityLabel("Top podcasts carousel")
            }
        }
    }

    private func categoryChip(name: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(name)
                .font(MartianTheme.Typography.chip)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(isSelected ? appAccent : MartianTheme.surface)
                .foregroundColor(isSelected ? .black : MartianTheme.textPrimary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Main Feed

    private var mainFeedSection: some View {
        VStack(alignment: .leading, spacing: MartianTheme.Layout.sectionInnerGap(for: screenClass)) {
            inlineSectionHeader(
                title: viewModel.selectedCategory.map { "Popular in \($0.name)" } ?? "Popular Right Now",
                systemImage: viewModel.selectedCategory == nil ? "chart.line.uptrend.xyaxis" : "tag"
            )

            if viewModel.isLoadingTrending && viewModel.trendingPodcasts.isEmpty {
                sectionLoader
            } else if viewModel.trendingPodcasts.isEmpty {
                sectionEmpty(message: "No podcasts found for this category yet.")
            } else {
                VStack(spacing: 0) {
                    ForEach(viewModel.trendingPodcasts.prefix(20)) { podcast in
                        NavigationLink(value: podcast) {
                            DiscoveryRow(
                                podcast: podcast,
                                isSubscribed: viewModel.isSubscribed(podcast),
                                isFavorite: viewModel.isFavorite(podcast),
                                isSubscribing: viewModel.isSubscribing(podcast),
                                onSubscribe: { Task { await viewModel.subscribe(to: podcast) } }
                            )
                        }
                        .buttonStyle(.plain)
                        .martianStandardRowSeparator()
                    }
                }
            }
        }
    }

    // MARK: - Shared Section Components

    private func pinnedSectionHeader<Content: View>(
        topPadding: CGFloat = 0,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.top, topPadding)
            .padding(.bottom, ScrollTitleHeaderLayout.sectionBottomSpacing)
            .background(ScrollTitleSectionBackground())
    }

    private func topLevelSectionHeader<TrailingContent: View>(
        title: String,
        systemImage: String,
        topPadding: CGFloat = 0,
        @ViewBuilder trailingContent: () -> TrailingContent
    ) -> some View {
        pinnedSectionHeader(topPadding: topPadding) {
            HStack(alignment: .firstTextBaseline) {
                inlineSectionHeader(title: title, systemImage: systemImage)
                Spacer()
                trailingContent()
            }
        }
    }

    private var browseByCategoryHeader: some View {
        pinnedSectionHeader {
            browseByCategoryHeaderContent
        }
        .id(Self.mainFeedHeaderScrollTarget)
    }

    private var browseByCategoryHeaderContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                inlineSectionHeader(title: "Browse by Category", systemImage: "square.grid.2x2")
                Spacer()

                if !viewModel.categories.isEmpty {
                    NavigationLink(value: DiscoveryRoute.allCategories) {
                        Text("All Categories")
                            .font(MartianTheme.Typography.chip)
                            .foregroundColor(appAccent)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, MartianTheme.Layout.contentHorizontal(for: screenClass))
                }
            }

            if !viewModel.categories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        categoryChip(name: "All", isSelected: viewModel.selectedCategory == nil) {
                            handleCategorySelection(nil)
                        }

                        ForEach(viewModel.categoryChips) { category in
                            categoryChip(
                                name: category.name,
                                isSelected: viewModel.selectedCategory?.id == category.id
                            ) {
                                handleCategorySelection(category)
                            }
                        }
                    }
                    .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
                }
                .padding(.top, 2)
            }
        }
    }

    private func handleCategorySelection(_ category: PodcastCategory?) {
        guard viewModel.selectedCategory?.id != category?.id else { return }

        Task { @MainActor in
            await viewModel.selectCategory(category)
            await Task.yield()
            scrollToBrowseCategoryRequest += 1
        }
    }

    private func inlineSectionHeader(title: String, systemImage: String) -> some View {
        HStack(spacing: 6) {
            MartianSymbolIcon(systemName: systemImage, role: .sectionHeader, tint: appAccent)
            Text(title)
                .font(MartianTheme.Typography.sectionTitle)
                .foregroundColor(MartianTheme.textPrimary)
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
    }

    private var firstSectionTopPadding: CGFloat {
        Self.firstSectionTopSpacing
    }

    private var sectionLoader: some View {
        HStack {
            Spacer()
            ProgressView()
            Spacer()
        }
        .frame(height: 100)
    }

    private func sectionEmpty(message: String) -> some View {
        Text(message)
            .font(MartianTheme.Typography.rowMeta)
            .foregroundColor(MartianTheme.textSecondary)
            .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
            .frame(height: 60)
    }

    // MARK: - State Views

    private var loadingView: some View {
            VStack(spacing: 16) {
            ProgressView()
                .scaleEffect(1.2)
            Text("Loading...")
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(message: String) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 40))
                .foregroundColor(MartianTheme.textSecondary)

            Text(message)
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
                .multilineTextAlignment(.center)

            Button {
                viewModel.retry()
            } label: {
                HStack {
                    Image(systemName: "arrow.clockwise")
                    Text("Retry")
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(appAccent)
                .foregroundColor(.white)
                .cornerRadius(10)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptySearchView(query: String) -> some View {
        PageSearchEmptyState(
            query: query,
            message: "Try a podcast title, host name, or a broader keyword."
        )
    }
}

struct AllCategoriesView: View {
    let categories: [PodcastCategory]
    let podcastViewModel: PodcastViewModel
    let playerViewModel: PlayerViewModel
    let presentationViewModel: PlayerPresentationViewModel

    @State private var searchText = ""

    private var filteredCategories: [PodcastCategory] {
        let sorted = categories.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return sorted }
        return sorted.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
    }

    var body: some View {
        ZStack {
            MartianTheme.backgroundGradient
                .ignoresSafeArea()

            if filteredCategories.isEmpty {
                Text("No categories found")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
            } else {
                List {
                    ForEach(filteredCategories) { category in
                        NavigationLink(value: DiscoveryRoute.category(category)) {
                            HStack {
                                Text(category.name)
                                    .font(MartianTheme.Typography.rowTitle)
                                    .foregroundColor(MartianTheme.textPrimary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundColor(MartianTheme.textSecondary)
                                    .font(.caption.weight(.semibold))
                            }
                            .martianRowSurface()
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .martianStandardListRow(artworkSize: 0)
                    }
                }
                .martianListScaffold()
            }
        }
        .navigationTitle("All Categories")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search categories")
    }
}

 struct TopChartsListView: View {
    @StateObject private var viewModel: TopChartsListViewModel
    private let podcastViewModel: PodcastViewModel
    private let playerViewModel: PlayerViewModel
    private let presentationViewModel: PlayerPresentationViewModel
    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass

    init(
        podcastViewModel: PodcastViewModel,
        playerViewModel: PlayerViewModel,
        presentationViewModel: PlayerPresentationViewModel,
        seedPodcasts: [DiscoveredPodcast] = []
    ) {
        self.podcastViewModel = podcastViewModel
        self.playerViewModel = playerViewModel
        self.presentationViewModel = presentationViewModel
        _viewModel = StateObject(wrappedValue: TopChartsListViewModel(
            podcastViewModel: podcastViewModel,
            seedPodcasts: seedPodcasts
        ))
    }

    var body: some View {
        ZStack {
            MartianTheme.backgroundGradient
                .ignoresSafeArea()

            if viewModel.isLoading {
                loadingView
            } else if let error = viewModel.errorMessage, viewModel.podcasts.isEmpty {
                errorView(message: error)
            } else if viewModel.podcasts.isEmpty {
                emptyView
            } else {
                List {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Most popular podcasts right now in \(viewModel.userCountryName).")
                                .font(MartianTheme.Typography.rowTitle)
                                .foregroundColor(MartianTheme.textPrimary)
                            Text("A quick way to sample what listeners near you are opening first.")
                                .font(MartianTheme.Typography.rowDescription)
                                .foregroundColor(MartianTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
                        .padding(.vertical, 4)
                        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)

                        ForEach(Array(viewModel.podcasts.enumerated()), id: \.element.id) { index, podcast in
                            TopChartRow(
                                rank: index + 1,
                                podcast: podcast,
                                isSubscribed: viewModel.isSubscribed(podcast),
                                isFavorite: viewModel.isFavorite(podcast),
                                isSubscribing: viewModel.isSubscribing(podcast),
                                onSubscribe: { Task { await viewModel.subscribe(to: podcast) } }
                            )
                            .background { NavigationLink(value: podcast) { EmptyView() }.opacity(0) }
                            .martianStandardListRow(artworkSize: TopChartRow.leadingWidth)
                        }
                    }
                }
                .martianListScaffold()
            }
        }
        .navigationTitle("Top 25")
        .navigationBarTitleDisplayMode(.large)
        .task { await viewModel.load() }
    }

    private var loadingView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .scaleEffect(1.2)
            Text("Loading top podcasts...")
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyView: some View {
        Text("No top podcasts found right now.")
            .font(MartianTheme.Typography.rowMeta)
            .foregroundColor(MartianTheme.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(message: String) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 40))
                .foregroundColor(MartianTheme.textSecondary)

            Text(message)
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
                .multilineTextAlignment(.center)

            Button {
                Task { await viewModel.reload() }
            } label: {
                HStack {
                    Image(systemName: "arrow.clockwise")
                    Text("Retry")
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(appAccent)
                .foregroundColor(.white)
                .cornerRadius(10)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
final class TopChartsListViewModel: ObservableObject {
    @Published var podcasts: [DiscoveredPodcast] = []
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var subscribingFeedURLs: Set<String> = []
    @Published var justSubscribedFeedURLs: Set<String> = []

    let userCountryName: String

    private let userCountryCode: String
    private let discoveryService: PodcastDiscoveryProviding
    private weak var podcastViewModel: PodcastViewModel?

    convenience init(podcastViewModel: PodcastViewModel, seedPodcasts: [DiscoveredPodcast] = []) {
        self.init(
            podcastViewModel: podcastViewModel,
            discoveryService: PodcastDiscoveryService.shared,
            seedPodcasts: seedPodcasts
        )
    }

    init(
        podcastViewModel: PodcastViewModel,
        discoveryService: PodcastDiscoveryProviding,
        seedPodcasts: [DiscoveredPodcast] = []
    ) {
        let regionCode = Locale.current.region?.identifier ?? "us"
        self.userCountryCode = regionCode.lowercased()
        self.userCountryName = Locale.current.localizedString(forRegionCode: regionCode) ?? "United States"
        self.podcastViewModel = podcastViewModel
        self.discoveryService = discoveryService
        self.podcasts = seedPodcasts
    }

    @Published var subscribedFeedURLs: Set<String> = []
    @Published var favoriteFeedURLs: Set<String> = []

    func refreshSubscribedFeedURLs() {
        guard let vm = podcastViewModel else { return }
        subscribedFeedURLs = Set(vm.podcasts.compactMap { podcast in
            guard let feedURL = podcast.feedURL, !feedURL.isEmpty else { return nil }
            return PodcastService.normalizeURL(feedURL)
        })
        favoriteFeedURLs = Set(vm.podcasts.compactMap { podcast in
            guard podcast.isFavorite,
                  let feedURL = podcast.feedURL,
                  !feedURL.isEmpty else { return nil }
            return PodcastService.normalizeURL(feedURL)
        })
    }

    func isSubscribed(_ podcast: DiscoveredPodcast) -> Bool {
        let normalizedFeedURL = PodcastService.normalizeURL(podcast.feedURL)
        return subscribedFeedURLs.contains(normalizedFeedURL) || justSubscribedFeedURLs.contains(normalizedFeedURL)
    }

    func isFavorite(_ podcast: DiscoveredPodcast) -> Bool {
        favoriteFeedURLs.contains(PodcastService.normalizeURL(podcast.feedURL))
    }

    func isSubscribing(_ podcast: DiscoveredPodcast) -> Bool {
        subscribingFeedURLs.contains(PodcastService.normalizeURL(podcast.feedURL))
    }

    func load() async {
        let hasSeeds = !podcasts.isEmpty
        if hasSeeds {
            // Seeds are already visible — fetch the full list silently in the background
            do {
                podcasts = try await discoveryService.topCharts(country: userCountryCode, limit: 25)
                refreshSubscribedFeedURLs()
            } catch {
                // Seeds remain visible; swallow the error
            }
            return
        }
        await reload()
    }

    func reload() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            podcasts = try await discoveryService.topCharts(country: userCountryCode, limit: 25)
            refreshSubscribedFeedURLs()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func subscribe(to podcast: DiscoveredPodcast) async {
        guard let podcastViewModel else { return }
        guard !isSubscribed(podcast), !isSubscribing(podcast) else { return }

        let normalizedFeedURL = PodcastService.normalizeURL(podcast.feedURL)
        subscribingFeedURLs.insert(normalizedFeedURL)
        defer { subscribingFeedURLs.remove(normalizedFeedURL) }

        do {
            _ = try await podcastViewModel.podcastService.subscribe(to: podcast.feedURL)
            justSubscribedFeedURLs.insert(normalizedFeedURL)
            refreshSubscribedFeedURLs()
            podcastViewModel.loadPodcasts()
        } catch PodcastServiceError.alreadySubscribed {
            justSubscribedFeedURLs.insert(normalizedFeedURL)
            refreshSubscribedFeedURLs()
        } catch {
            errorMessage = "Failed to subscribe: \(error.localizedDescription)"
        }
    }
}

private struct DiscoveryNavigationRow: View {
    let title: String
    var subtitle: String? = nil
    let systemImage: String
    @Environment(\.appAccent) private var appAccent

    var body: some View {
        HStack(spacing: MartianTheme.Layout.listRowHStackSpacing) {
            MartianSymbolIcon(systemName: systemImage, role: .rowBadge, tint: appAccent)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(MartianTheme.Typography.rowTitle)
                    .foregroundColor(MartianTheme.textPrimary)

                if let subtitle {
                    Text(subtitle)
                        .font(MartianTheme.Typography.rowDescription)
                        .foregroundColor(MartianTheme.textSecondary)
                        .lineLimit(2)
                }
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundColor(MartianTheme.textSecondary)
        }
        .martianRowSurface()
    }
}

// MARK: - Top Charts Carousel Card

 struct TopChartsCarouselCard: View {
    let rank: Int
    let podcast: DiscoveredPodcast
    let isSubscribed: Bool
    let isFavorite: Bool
    let isSubscribing: Bool
    @Environment(\.appAccent) private var appAccent
    let onSubscribe: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                artwork

                VStack {
                    HStack {
                        if isFavorite {
                            FavoritePodcastBadge()
                        }

                        Spacer()
                        artworkActionBadge
                    }

                    Spacer()
                }
                .padding(10)
            }

            rankedTitleBlock
        }
        .frame(width: cardWidth, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var rankedTitleText: String {
        "\(rank). \(podcast.title)"
    }

    private var rankedTitleBlock: some View {
        ZStack(alignment: .topLeading) {
            PodcastTitleText(text: "Line\nLine", lineLimit: 2)
                .hidden()
                .accessibilityHidden(true)

            PodcastTitleText(text: rankedTitleText, lineLimit: 2)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var artwork: some View {
        CachedAsyncImage(url: discoveryArtworkURL(from: podcast.artworkURL)) { image in
            image
                .resizable()
                .aspectRatio(contentMode: .fill)
        } placeholder: { failed in
            artworkPlaceholder
                .overlay { if !failed { ProgressView().tint(MartianTheme.textSecondary) } }
        }
        .frame(width: cardWidth, height: cardWidth)
        .clipShape(RoundedRectangle(cornerRadius: MartianTheme.Layout.rowCornerRadius, style: .continuous))
    }

    private var cardWidth: CGFloat {
        MartianTheme.Layout.carouselCardWidth
    }

    @ViewBuilder
    private var artworkActionBadge: some View {
        if isSubscribing {
            ProgressView()
                .controlSize(.small)
                .tint(MartianTheme.textPrimary)
                .shadow(color: .black.opacity(0.28), radius: 3, x: 0, y: 1)
        } else if isSubscribed {
            Image(systemName: "checkmark")
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(.white)
                .shadow(color: .black.opacity(0.35), radius: 3, x: 0, y: 1)
        } else {
            Button(action: onSubscribe) {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.35), radius: 3, x: 0, y: 1)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Subscribe to \(podcast.title)")
        }
    }

    private var artworkPlaceholder: some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(appAccent.opacity(0.3))
            .overlay(
                Image(systemName: "mic.fill")
                    .font(.largeTitle)
                    .foregroundColor(appAccent)
            )
    }
}

// MARK: - Top Chart Row (Numbered List Item)

 struct TopChartRow: View {
    let rank: Int
    let podcast: DiscoveredPodcast
    let isSubscribed: Bool
    let isFavorite: Bool
    let isSubscribing: Bool
    @Environment(\.appAccent) private var appAccent
    @Environment(\.displayScale) private var displayScale
    let onSubscribe: () -> Void

    private static let rankWidth: CGFloat = 30
    /// Rank number + artwork + gap: where this row's text starts, past the content margin.
    static let leadingWidth = rankWidth + MartianTheme.Layout.rowContentSpacing + MartianTheme.Layout.rowArtworkSize

    var body: some View {
        HStack(spacing: MartianTheme.Layout.rowContentSpacing) {
            // Rank number
            Text("\(rank)")
                .font(.title2.weight(.bold))
                .foregroundColor(appAccent)
                .frame(width: Self.rankWidth, alignment: .center)

            // Artwork
            CachedAsyncImage(
                url: discoveryArtworkURL(from: podcast.artworkURL),
                maxPixelSize: MartianTheme.Layout.artworkPixelSize(points: MartianTheme.Layout.rowArtworkSize, scale: displayScale)
            ) { image in
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } placeholder: { failed in
                artworkPlaceholder
                    .overlay { if !failed { ProgressView().tint(MartianTheme.textSecondary) } }
            }
            .frame(width: MartianTheme.Layout.rowArtworkSize, height: MartianTheme.Layout.rowArtworkSize)
            .clipShape(RoundedRectangle(cornerRadius: MartianTheme.Layout.rowArtworkCornerRadius, style: .continuous))
            .overlay(alignment: .topTrailing) {
                if isFavorite {
                    FavoritePodcastBadge(size: 16, font: .system(size: 9, weight: .bold))
                        .padding(3)
                }
            }

            // Text
            DiscoveryRowText(title: podcast.title, author: podcast.author)

            Spacer(minLength: 0)

            // Subscribe
            chartSubscribeButton
        }
        .martianRowSurface()
    }

    @ViewBuilder
    private var chartSubscribeButton: some View {
        if isSubscribing {
            ProgressView()
                .frame(width: 28, height: 28)
        } else if isSubscribed {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundColor(MartianTheme.textSecondary)
        } else {
            Button(action: onSubscribe) {
                Image(systemName: "plus.circle.fill")
                    .font(.title3)
                    .foregroundColor(appAccent)
            }
            .buttonStyle(.borderless)
        }
    }

    private var artworkPlaceholder: some View {
        RoundedRectangle(cornerRadius: MartianTheme.Layout.rowArtworkCornerRadius, style: .continuous)
            .fill(appAccent.opacity(0.3))
            .overlay(
                Image(systemName: "mic.fill")
                    .font(.body)
                    .foregroundColor(appAccent)
            )
    }
}

// MARK: - Discovery Row

 struct DiscoveryRow: View {
    let podcast: DiscoveredPodcast
    let isSubscribed: Bool
    let isFavorite: Bool
    let isSubscribing: Bool
    let onSubscribe: () -> Void
    @Environment(\.appAccent) private var appAccent
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        HStack(alignment: .center, spacing: MartianTheme.Layout.rowContentSpacing) {
            CachedAsyncImage(
                url: discoveryArtworkURL(from: podcast.artworkURL),
                maxPixelSize: MartianTheme.Layout.artworkPixelSize(points: MartianTheme.Layout.rowArtworkSize, scale: displayScale)
            ) { image in
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } placeholder: { failed in
                artworkPlaceholder
                    .overlay { if !failed { ProgressView().tint(MartianTheme.textSecondary) } }
            }
            .frame(width: MartianTheme.Layout.rowArtworkSize, height: MartianTheme.Layout.rowArtworkSize)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: MartianTheme.Layout.rowArtworkCornerRadius, style: .continuous))
            .overlay(alignment: .topTrailing) {
                if isFavorite {
                    FavoritePodcastBadge(size: 16, font: .system(size: 9, weight: .bold))
                        .padding(3)
                }
            }

            // Text content — fills available width so title wraps properly
            DiscoveryRowText(
                title: podcast.title,
                author: podcast.author,
                description: podcast.description.isEmpty ? nil : podcast.description.strippingHTMLTags()
            )
            .frame(maxWidth: .infinity, alignment: .leading)

            // Subscribe button
            subscribeButton
        }
        .martianRowSurface()
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var subscribeButton: some View {
        if isSubscribing {
            ProgressView()
                .frame(width: 32, height: 32)
        } else if isSubscribed {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundColor(MartianTheme.textSecondary)
        } else {
            Button(action: onSubscribe) {
                Image(systemName: "plus.circle.fill")
                    .font(.title3)
                    .foregroundColor(appAccent)
            }
            .buttonStyle(.borderless)
        }
    }

    private var artworkPlaceholder: some View {
        // Plain Rectangle — the outer clip shape handles corner rounding
        Rectangle()
            .fill(appAccent.opacity(0.3))
            .overlay(
                Image(systemName: "mic.fill")
                    .font(.title3)
                    .foregroundColor(appAccent)
            )
    }
}

/// Title / author / optional description in the shared row text styles.
private struct DiscoveryRowText: View {
    let title: String
    let author: String
    var description: String? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: MartianTheme.Layout.listRowTextVStackSpacing) {
            Text(title)
                .font(MartianTheme.Typography.listRowTitle)
                .foregroundColor(MartianTheme.textPrimary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .multilineTextAlignment(.leading)
            let trimmedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedAuthor.isEmpty {
                Text(trimmedAuthor)
                    .font(MartianTheme.Typography.listRowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                    .lineLimit(1)
            }
            if let description, !description.isEmpty {
                Text(description)
                    .font(MartianTheme.Typography.rowDescription)
                    .foregroundColor(MartianTheme.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
    }
}

@MainActor
private func discoveryArtworkURL(from rawValue: String?) -> URL? {
    guard let normalized = PodcastService.normalizedArtworkURLString(rawValue),
          var components = URLComponents(string: normalized) else {
        return nil
    }

    let scheme = components.scheme?.lowercased()
    if scheme == nil || scheme == "http" {
        components.scheme = "https"
    }

    guard components.scheme?.lowercased() == "https" else {
        return nil
    }

    return components.url
}
