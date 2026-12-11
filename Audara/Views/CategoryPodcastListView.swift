//
//  CategoryPodcastListView.swift
//  Audara
//
//  Created on 2026-03-04.
//
//  Top podcasts for a specific category
//

import SwiftUI
import CoreData

// MARK: - ViewModel

@MainActor
class CategoryPodcastListViewModel: ObservableObject {

    @Published var podcasts: [DiscoveredPodcast] = []
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var subscribingFeedURLs: Set<String> = []
    @Published var justSubscribedFeedURLs: Set<String> = []

    let category: PodcastCategory
    let userCountryCode: String
    private let discoveryService: PodcastDiscoveryProviding
    private weak var podcastViewModel: PodcastViewModel?

    convenience init(category: PodcastCategory, podcastViewModel: PodcastViewModel, seedPodcasts: [DiscoveredPodcast] = []) {
        self.init(
            category: category,
            podcastViewModel: podcastViewModel,
            discoveryService: PodcastDiscoveryService.shared,
            seedPodcasts: seedPodcasts
        )
    }

    init(category: PodcastCategory, podcastViewModel: PodcastViewModel, discoveryService: PodcastDiscoveryProviding, seedPodcasts: [DiscoveredPodcast] = []) {
        let regionCode = Locale.current.region?.identifier ?? "us"
        self.category = category
        self.userCountryCode = regionCode.lowercased()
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
        if !hasSeeds {
            isLoading = true
            errorMessage = nil
        }
        defer { if !hasSeeds { isLoading = false } }

        do {
            podcasts = try await discoveryService.topCharts(
                country: userCountryCode,
                categoryName: category.name,
                limit: 50
            )
            refreshSubscribedFeedURLs()
        } catch {
            if !hasSeeds {
                errorMessage = error.localizedDescription
            }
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

// MARK: - View

struct CategoryPodcastListView: View {

    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    @StateObject private var viewModel: CategoryPodcastListViewModel
    private let podcastViewModel: PodcastViewModel
    private let playerViewModel: PlayerViewModel
    private let presentationViewModel: PlayerPresentationViewModel

    init(
        category: PodcastCategory,
        podcastViewModel: PodcastViewModel,
        playerViewModel: PlayerViewModel,
        presentationViewModel: PlayerPresentationViewModel,
        seedPodcasts: [DiscoveredPodcast] = []
    ) {
        self.podcastViewModel = podcastViewModel
        self.playerViewModel = playerViewModel
        self.presentationViewModel = presentationViewModel
        _viewModel = StateObject(wrappedValue: CategoryPodcastListViewModel(
            category: category,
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
                            Text("Top podcasts in \(viewModel.category.name)")
                                .font(MartianTheme.Typography.rowTitle)
                                .foregroundColor(MartianTheme.textPrimary)
                            Text("A focused shortlist to help you scan this category quickly.")
                                .font(MartianTheme.Typography.rowDescription)
                                .foregroundColor(MartianTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
                        .padding(.vertical, 4)
                        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)

                        ForEach(viewModel.podcasts) { podcast in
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
                            .martianStandardListRow()
                        }
                    }
                }
                .martianListScaffold()
            }
        }
        .navigationTitle(viewModel.category.name)
        .navigationBarTitleDisplayMode(.large)
        .task { await viewModel.load() }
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

    private var emptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 40))
                .foregroundColor(MartianTheme.textSecondary)
            Text("No top podcasts found in \(viewModel.category.name)")
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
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
                Task { await viewModel.load() }
            } label: {
                HStack {
                    Image(systemName: "arrow.clockwise")
                    Text("Retry")
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(appAccent)
                .foregroundColor(.black)
                .cornerRadius(10)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

}
