//
//  MainTabView.swift
//  Audara
//
//  Main tab bar navigation: Home, Audiobooks, Podcasts, Playlists, Discover
//

import SwiftUI
import CoreData

enum MainTab: String, CaseIterable {
    case library = "Audiobooks"
    case podcasts = "Podcasts"
    case home = "Home"
    case playlists = "Playlists"
    case discover = "Discover"

    var icon: String {
        switch self {
        case .library: return "books.vertical"
        case .podcasts: return "mic"
        case .home: return "house"
        case .playlists: return "list.bullet.rectangle.portrait"
        case .discover: return "magnifyingglass"
        }
    }
}

struct MainTabView: View {
    @StateObject private var libraryViewModel: LibraryViewModel
    @StateObject private var playbackModels: MainTabPlaybackModels
    @StateObject private var podcastViewModel: PodcastViewModel
    @StateObject private var playlistViewModel: PlaylistViewModel
    @StateObject private var homeViewModel: HomeViewModel
    @StateObject private var discoveryViewModel: PodcastDiscoveryViewModel
    @Namespace private var playbackTransitionNamespace
    /// Destination and selected detail IDs, held above the compact/wide layout switch.
    @State private var navigation = AdaptiveNavigationModel()
    @State private var isShowingDocumentPicker = false
    @State private var tabBarHeight: CGFloat = 49
    @State private var fallbackPlayerHeight = MiniPlayerView.height
    @ObservedObject private var storytellerProgress = StorytellerProgressBridge.shared
    @State private var showPlaybackRateDialog = false
    @State private var showSleepTimerDialog = false
    @State private var isScrubbingWidePlayer = false
    @State private var lastHandledCompletionPlayableId: UUID?
    @State private var lastHandledCompletionAt: Date = .distantPast
    @State private var screenWidth: CGFloat = 393  // sensible iPhone default
    @State private var screenHeight: CGFloat = 852  // sensible iPhone default
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.appAccent) private var appAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AppPreferenceKey.accentColor) private var accentColorRaw: String = AccentColorOption.default.rawValue

    // SwiftUI re-runs this init whenever the parent re-evaluates and keeps only the first
    // view models, so nothing may be built here eagerly: StateObject's autoclosure runs once.
    // Eager construction (AO-001) also ran PlayerViewModel's setup inside AudaraApp's body,
    // which then observed the throwaway model and re-ran on every update it made: a
    // frame-rate loop of this init whenever something was loaded in the player.
    init(viewContext: NSManagedObjectContext) {
        let interval = PerformanceLogger.shared.beginInterval("MainTabView.init")
        let podcastService = MainTabSharedDependencies.podcastService
        _libraryViewModel = StateObject(wrappedValue: LibraryViewModel(viewContext: viewContext))
        _playbackModels = StateObject(wrappedValue: MainTabPlaybackModels(viewContext: viewContext))
        // Both StateObjects must share one PodcastViewModel; the box builds it on first use.
        let podcasts = BuildOnce { PodcastViewModel(podcastService: podcastService) }
        _podcastViewModel = StateObject(wrappedValue: podcasts.value)
        _discoveryViewModel = StateObject(wrappedValue: PodcastDiscoveryViewModel(podcastViewModel: podcasts.value))
        _playlistViewModel = StateObject(wrappedValue: PlaylistViewModel(viewContext: viewContext))
        _homeViewModel = StateObject(wrappedValue: HomeViewModel(viewContext: viewContext, podcastService: podcastService))
        PerformanceLogger.shared.endInterval(interval, result: "initialTab=\(MainTab.home.rawValue)")
    }

    private var playerViewModel: PlayerViewModel { playbackModels.player }
    private var presentationViewModel: PlayerPresentationViewModel { playbackModels.presentation }

    @ViewBuilder
    private func discoveryDestination(for route: DiscoveryRoute) -> some View {
        switch route {
        case .topCharts:
            TopChartsListView(
                podcastViewModel: podcastViewModel,
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel,
                seedPodcasts: discoveryViewModel.topChartPodcasts
            )
        case .allCategories:
            AllCategoriesView(
                categories: discoveryViewModel.categories,
                podcastViewModel: podcastViewModel,
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel
            )
        case .category(let category):
            CategoryPodcastListView(
                category: category,
                podcastViewModel: podcastViewModel,
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel,
                seedPodcasts: discoveryViewModel.seedPodcasts(for: category)
            )
            .onAppear { discoveryViewModel.recordCategoryInteraction(category) }
        }
    }

    private var isFullscreenPlayerPresented: Bool {
        presentationViewModel.showFullScreenPlayer
    }

    private var isPlaybackSurfacePresented: Bool {
        presentationViewModel.showFullScreenPlayer || presentationViewModel.previewEpisode != nil
    }

    // MARK: Destination roots (shared by the compact tabs and the wide split layout)

    private var homeRoot: some View {
        HomeContentView(
            homeViewModel: homeViewModel,
            playerViewModel: playerViewModel,
            presentationViewModel: presentationViewModel,
            podcastViewModel: podcastViewModel,
            playlistViewModel: playlistViewModel,
            onImportAudiobook: presentImport,
            onDiscoverPodcasts: { navigation.compactTab = .discover }
        )
    }

    private var audiobooksRoot: some View {
        AudiobooksLibraryView(
            viewModel: libraryViewModel,
            playerViewModel: playerViewModel,
            presentationViewModel: presentationViewModel,
            onImport: presentImport
        )
    }

    private var podcastsRoot: some View {
        PodcastSubscriptionsView(
            viewModel: podcastViewModel,
            playlistViewModel: playlistViewModel,
            playerViewModel: playerViewModel,
            presentationViewModel: presentationViewModel,
            onAddFeed: { podcastViewModel.showAddFeedSheet = true },
            onImportOPML: {
                podcastViewModel.startOPMLImport = true
                podcastViewModel.showAddFeedSheet = true
            }
        )
    }

    private var playlistsRoot: some View {
        PlaylistLibraryView(
            viewModel: playlistViewModel,
            podcastViewModel: podcastViewModel,
            playerViewModel: playerViewModel,
            presentationViewModel: presentationViewModel
        )
    }

    private var discoverStack: some View {
        NavigationStack {
            PodcastDiscoveryView(
                viewModel: discoveryViewModel,
                podcastViewModel: podcastViewModel,
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel
            )
            // Declared on the stack, not on the root view: the root's body is
            // re-evaluated inside its own pushed destinations, which would
            // register these a second time and break deeper links.
            .navigationDestination(for: DiscoveryRoute.self) { route in
                discoveryDestination(for: route)
            }
            .navigationDestination(for: DiscoveredPodcast.self) { podcast in
                PodcastPreviewView(
                    podcast: podcast,
                    podcastViewModel: podcastViewModel,
                    playerViewModel: playerViewModel,
                    presentationViewModel: presentationViewModel
                )
            }
        }
    }

    private var tabView: some View {
        TabView(selection: Bindable(navigation).compactTab) {
            // Home Tab (Default)
            NavigationStack { homeRoot }
                .tabItem { Label("Home", systemImage: MainTab.home.icon) }
                .tag(MainTab.home)

            // Audiobooks Tab
            NavigationStack { audiobooksRoot }
                .tabItem { Label("Audiobooks", systemImage: MainTab.library.icon) }
                .tag(MainTab.library)

            // Podcasts Tab
            if FeatureFlags.podcastsEnabled {
                NavigationStack { podcastsRoot }
                    .tabItem { Label("Podcasts", systemImage: MainTab.podcasts.icon) }
                    .tag(MainTab.podcasts)
            }

            if FeatureFlags.playlistsEnabled {
                // Playlists Tab
                NavigationStack { playlistsRoot }
                    .tabItem { Label("Playlists", systemImage: MainTab.playlists.icon) }
                    .tag(MainTab.playlists)
            }

            // Discover Tab
            if FeatureFlags.podcastsEnabled {
                discoverStack
                    .tabItem { Label("Discover", systemImage: MainTab.discover.icon) }
                    .tag(MainTab.discover)
            }
        }
        .toolbar(isFullscreenPlayerPresented ? .hidden : .visible, for: .tabBar)
        .background(TabBarHeightReader(tabBarHeight: $tabBarHeight))
        .opacity(isFullscreenPlayerPresented ? 0 : 1)
        .allowsHitTesting(!isPlaybackSurfacePresented)
        .accessibilityHidden(isPlaybackSurfacePresented)
    }

    /// iOS 26.1 adds an enabled flag, so empty playback never reserves an accessory gap.
    /// iOS 26.0, iPad, and accessibility text sizes retain a measured, wrapping dock.
    /// Dynamic Type changes only the enabled flag; the TabView subtree stays stable.
    private var usesNativePlaybackAccessory: Bool {
        if #available(iOS 26.1, *), UIDevice.current.userInterfaceIdiom == .phone {
            return !dynamicTypeSize.isAccessibilitySize
        }
        return false
    }

    private var browsingPlayerClearance: CGFloat {
        guard !usesNativePlaybackAccessory,
              playerViewModel.currentPlayable != nil,
              presentationViewModel.presentationState == .mini else { return 0 }
        return fallbackPlayerHeight + 16
    }

    @ViewBuilder
    private var playbackTabs: some View {
        if #available(iOS 26.1, *), UIDevice.current.userInterfaceIdiom == .phone {
            tabView.tabViewBottomAccessory(isEnabled: usesNativePlaybackAccessory && playerViewModel.currentPlayable != nil
                && presentationViewModel.presentationState == .mini
                && presentationViewModel.previewEpisode == nil) {
                MiniPlayerView(playerViewModel: playerViewModel,
                               presentationViewModel: presentationViewModel,
                               artworkNamespace: playbackTransitionNamespace,
                               isNativeAccessory: true)
            }
        } else {
            tabView
        }
    }

    /// Wide iPad windows get the sidebar layout; iPhone and narrow windows keep the tabs.
    private var layoutMode: AdaptiveLayoutMode {
        AdaptiveLayoutMode.resolve(
            isPad: UIDevice.current.userInterfaceIdiom == .pad,
            horizontalSizeClass: horizontalSizeClass,
            windowWidth: screenWidth,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    private var playbackChrome: PlaybackChromeLayout {
        PlaybackChromeLayout.resolve(
            layout: layoutMode,
            hasCurrentItem: playerViewModel.currentPlayable != nil,
            presentationState: presentationViewModel.presentationState
        )
    }

    @ViewBuilder
    private func wideDetail(for destination: SidebarDestination) -> some View {
        switch destination {
        case .home: NavigationStack { homeRoot }
        case .audiobooks:
            WideAudiobooksPane(
                libraryViewModel: libraryViewModel,
                navigation: navigation,
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel,
                showsNowPlaying: playbackChrome.showsPlayerInDetail,
                list: { NavigationStack { audiobooksRoot } },
                nowPlaying: { widePlayer }
            )
        case .podcasts:
            WidePodcastsPane(
                podcastViewModel: podcastViewModel,
                navigation: navigation,
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel,
                showsNowPlaying: playbackChrome.showsPlayerInDetail,
                list: { NavigationStack { podcastsRoot } },
                nowPlaying: { widePlayer }
            )
        case .playlists: NavigationStack { playlistsRoot }
        case .discover: discoverStack
        case .settings: NavigationStack { SettingsView() }
        }
    }

    private var wideLayout: some View {
        WideSplitLayout(
            navigation: navigation,
            showsDock: playbackChrome.showsDock,
            showsPlayerInDetail: playbackChrome.showsPlayerInDetail,
            detail: { wideDetail(for: $0) },
            dock: {
                MiniPlayerView(
                    playerViewModel: playerViewModel,
                    presentationViewModel: presentationViewModel,
                    artworkNamespace: playbackTransitionNamespace
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fallbackPlayerHeight = $0 }
            },
            player: { widePlayer }
        )
        .environment(\.libraryDetailRouter, libraryDetailRouter)
        // Only the episode preview covers the wide layout; Now Playing sits inside it.
        .allowsHitTesting(presentationViewModel.previewEpisode == nil)
        .accessibilityHidden(presentationViewModel.previewEpisode != nil)
    }

    /// The existing player, shown in the wide layout's detail area with the same view
    /// model and controls. Closing it returns to the detail it covered.
    private var widePlayer: some View {
        FullScreenPlayerView(
            playerViewModel: playerViewModel,
            presentationViewModel: presentationViewModel,
            onSpeed: { showPlaybackRateDialog = true },
            onSleep: { showSleepTimerDialog = true },
            artworkNamespace: playbackTransitionNamespace,
            isScrubbingProgressBar: $isScrubbingWidePlayer,
            isEmbeddedInDetail: true
        )
    }

    /// Library rows open details beside their list through stable IDs; selecting never plays.
    private var libraryDetailRouter: LibraryDetailRouter {
        let navigation = navigation
        return LibraryDetailRouter(
            selectedAudiobookID: navigation.selectedAudiobookID,
            selectedPodcastID: navigation.selectedPodcastID,
            showAudiobook: { navigation.selectAudiobook($0) },
            showPodcast: { navigation.selectPodcast($0) }
        )
    }

    private var mainContent: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        screenWidth = geo.size.width
                        screenHeight = geo.size.height
                    }
                    .onChange(of: geo.size.width) { _, v in screenWidth = v }
                    .onChange(of: geo.size.height) { _, v in screenHeight = v }
            }
            .frame(height: 0)

            Group {
                if layoutMode == .wide {
                    // The dock sits inside the detail column and insets its content itself.
                    wideLayout
                        .environment(\.miniPlayerClearance, 0)
                } else {
                    playbackTabs
                        .environment(\.miniPlayerClearance, browsingPlayerClearance)
                }
            }
            .environment(\.adaptiveLayoutMode, layoutMode)
            .zIndex(10)
            .environment(\.screenClass, MartianTheme.ScreenClass.forWidth(screenWidth))

            // Import progress is app-wide: the picker can be raised from Home as
            // well as the Audiobooks tab, and the user may switch tabs mid-import.
            if libraryViewModel.isImporting {
                VStack {
                    ImportProgressOverlay(viewModel: libraryViewModel)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(13)
            }

            // A newer spot from another Storyteller app: offered, never applied automatically.
            if let offer = storytellerProgress.offer {
                VStack {
                    StorytellerOfferBanner(
                        offer: offer,
                        onContinue: { storytellerProgress.acceptOffer() },
                        onDismiss: { storytellerProgress.dismissOffer() }
                    )
                    .padding(.horizontal, 16)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(.easeInOut(duration: 0.25), value: offer)
                .zIndex(14)
            }

            PlaybackSurfaceContainer(
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel,
                showPlaybackRateDialog: $showPlaybackRateDialog,
                showSleepTimerDialog: $showSleepTimerDialog,
                tabBarHeight: layoutMode == .wide ? 0 : tabBarHeight,
                screenHeight: screenHeight,
                usesNativePlaybackAccessory: usesNativePlaybackAccessory,
                chrome: playbackChrome,
                isWideLayout: layoutMode == .wide,
                playbackTransitionNamespace: playbackTransitionNamespace,
                miniPlayerHeight: $fallbackPlayerHeight
            )
            .zIndex(12)
        }
    }

    var body: some View {
        mainContent
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: libraryViewModel.isImporting)
        .sheet(isPresented: $isShowingDocumentPicker) {
            DocumentPicker(viewModel: libraryViewModel)
        }
        .sheet(item: $libraryViewModel.pendingReview) { review in
            ImportOrderReviewSheet(
                review: review,
                onConfirm: { libraryViewModel.confirmPendingReview() },
                onCancel: { libraryViewModel.cancelPendingReview() }
            )
        }
        .sheet(isPresented: Binding(
            get: { FeatureFlags.podcastsEnabled && podcastViewModel.showAddFeedSheet },
            set: { podcastViewModel.showAddFeedSheet = $0 }
        )) {
            AddFeedSheet(viewModel: podcastViewModel)
        }
        .playlistSheets(
            playlistViewModel: playlistViewModel,
            podcastViewModel: podcastViewModel,
            playerViewModel: playerViewModel,
            presentationViewModel: presentationViewModel
        )
        .sheet(isPresented: Bindable(playerViewModel).showBookmarks) {
            BookmarkListView(viewModel: playerViewModel)
        }
        .sheet(isPresented: Bindable(playerViewModel).showChapterList) {
            ChapterListView(viewModel: playerViewModel)
        }
        .alert("Playback Error", isPresented: Binding(
            get: { playerViewModel.error != nil },
            set: { if !$0 { playerViewModel.error = nil } }
        )) {
            Button("Retry") {
                Task { await playerViewModel.retryLoad() }
            }
            Button("Dismiss", role: .cancel) {
                playerViewModel.error = nil
            }
        } message: {
            Text(playerViewModel.error?.localizedDescription ?? "")
        }
        .sheet(isPresented: $showPlaybackRateDialog) {
            PlaybackSpeedSheet(playerViewModel: playerViewModel)
        }
        .confirmationDialog("Sleep Timer", isPresented: $showSleepTimerDialog, titleVisibility: .visible) {
            Button("Off") { playerViewModel.stopSleepTimer() }
            ForEach(playerViewModel.getSleepTimerOptions(), id: \.self) { minutes in
                Button("\(minutes) min") { playerViewModel.startSleepTimer(minutes: minutes) }
            }
        }
        // Bring player into focus when Watch starts playback on iPhone
        .onReceive(NotificationCenter.default.publisher(for: .watchRequestedPlaybackStart)) { _ in
            presentationViewModel.presentFullScreenPlayer()
        }
        .onReceive(NotificationCenter.default.publisher(for: .audaraOpenURL)) { notification in
            guard let url = notification.object as? URL,
                  url.host == "open" else { return }
            navigation.compactTab = .home
            if playerViewModel.currentPlayable != nil {
                presentationViewModel.presentFullScreenPlayer()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .appDidResumeActive)) { _ in
            // App-wide foreground refresh of release-window smart playlists.
            // Previously this only fired while PlaylistLibraryView was on
            // screen; hooking the app-wide resume signal ensures release-window
            // playlists refresh regardless of the active tab.
            SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.timeWindow)
            if FeatureFlags.podcastsEnabled {
                Task(priority: .background) {
                    await podcastViewModel.requestRefresh(trigger: .backgroundResume)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .playbackItemDidFinishNaturally)) { notification in
            Task { await handlePlaybackCompletionNotification(notification) }
        }
        .onChange(of: navigation.destination) { _, newValue in
            let interval = PerformanceLogger.shared.beginInterval(
                "MainTabView.selectedTabChanged",
                metadata: "tab=\(newValue.rawValue)"
            )
            StartupResponsivenessTracker.shared.markFirstInteractionAccepted(source: "tab:\(newValue.rawValue)")
            UITimings.tabSelected(String(describing: newValue))
            PerformanceLogger.shared.endInterval(interval)
        }
        .onChange(of: accentColorRaw) { _, newValue in
            let option = AccentColorOption(rawValue: newValue) ?? .default
            AudaraTabBarAppearance.apply(accent: option.uiColor)
            ArtworkCache.shared.flushAccentDependentEntries()
            playerViewModel.updateBaseAccent(option.color)
        }
        .onChange(of: playerViewModel.currentPlayable?.playableId) { oldValue, newValue in
            if newValue != nil {
                if !presentationViewModel.showFullScreenPlayer {
                    presentationViewModel.showMiniPlayer()
                }
            } else {
                presentationViewModel.hideMiniPlayer()
            }
        }
        .onAppear {
            let interval = PerformanceLogger.shared.beginInterval("MainTabView.onAppear")
            // Ensure consistent state on app launch
            if playerViewModel.currentPlayable != nil && presentationViewModel.presentationState == .hidden {
                presentationViewModel.showMiniPlayer()
            }
            // Load podcast data once on first appear
            if FeatureFlags.podcastsEnabled {
                podcastViewModel.loadPodcastsIfNeeded()
                podcastViewModel.scheduleStartupRefreshesIfNeeded()
            }
            StartupResponsivenessTracker.shared.markFirstFrameRendered()

            PerformanceLogger.shared.endInterval(
                interval,
                result: "selectedTab=\(navigation.destination.rawValue), currentPlayable=\(playerViewModel.currentPlayable != nil)"
            )
        }
    }

    private func presentImport() {
        if presentationViewModel.showFullScreenPlayer {
            presentationViewModel.dismissFullScreenPlayer {
                isShowingDocumentPicker = true
            }
        } else {
            isShowingDocumentPicker = true
        }
    }

    private func handlePlaybackCompletionNotification(_ notification: Notification) async {
        let now = Date()
        if let userInfo = notification.userInfo,
           let playableId = userInfo[PlaybackCompletionUserInfoKey.playableId] as? UUID {
            if lastHandledCompletionPlayableId == playableId,
               now.timeIntervalSince(lastHandledCompletionAt) < 1.0 {
                return
            }
            lastHandledCompletionPlayableId = playableId
            lastHandledCompletionAt = now
        }

        if await playerViewModel.handlePlaylistCompletionNotification(notification) {
            return
        }

        transitionToHomeWithMinimizedPlayer()
    }

    private func transitionToHomeWithMinimizedPlayer() {
        let completeTransition = {
            navigation.compactTab = .home
            if playerViewModel.currentPlayable != nil {
                presentationViewModel.showMiniPlayer()
            } else {
                presentationViewModel.hideMiniPlayer()
            }
        }

        if presentationViewModel.showFullScreenPlayer {
            presentationViewModel.dismissFullScreenPlayer(completion: completeTransition)
        } else {
            completeTransition()
        }
    }
}

@MainActor
private enum MainTabSharedDependencies {
    static let podcastService = PodcastService()
}

/// Holds MainTabView's @Observable player models. `State(wrappedValue:)` builds its value on
/// every init; `StateObject(wrappedValue:)` builds this holder once per view lifetime.
@MainActor
private final class MainTabPlaybackModels: ObservableObject {
    let player: PlayerViewModel
    let presentation = PlayerPresentationViewModel()

    init(viewContext: NSManagedObjectContext) {
        let accentRaw = UserDefaults.standard.string(forKey: AppPreferenceKey.accentColor) ?? ""
        let accent = AccentColorOption(rawValue: accentRaw)?.color ?? AccentColorOption.default.color
        player = PlayerViewModel(viewContext: viewContext, baseAccent: accent)
    }
}

/// Builds a value on first access only, so several StateObject autoclosures can share it.
@MainActor
private final class BuildOnce<Value> {
    private var make: (() -> Value)?
    private var built: Value?

    init(_ make: @escaping () -> Value) {
        self.make = make
    }

    var value: Value {
        if let built { return built }
        let value = make!()
        built = value
        make = nil
        return value
    }
}

private struct PlaybackSurfaceContainer: View {
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    @Binding var showPlaybackRateDialog: Bool
    @Binding var showSleepTimerDialog: Bool
    let tabBarHeight: CGFloat
    let screenHeight: CGFloat
    let usesNativePlaybackAccessory: Bool
    /// Which playback surfaces this overlay owns; the wide layout docks the mini player in its detail column.
    let chrome: PlaybackChromeLayout
    let isWideLayout: Bool
    let playbackTransitionNamespace: Namespace.ID

    @GestureState private var previewDragOffset: CGSize = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isScrubbingProgressBar = false
    @Binding var miniPlayerHeight: CGFloat

    private var showMiniPlayer: Bool {
        playerViewModel.currentPlayable != nil
            && presentationViewModel.presentationState == .mini
    }

    /// The overlay's own dock. The wide layout shows its dock in the detail column instead.
    private var showsOverlayDock: Bool {
        showMiniPlayer && !isWideLayout && (!usesNativePlaybackAccessory || presentationViewModel.previewEpisode != nil)
    }

    /// Space the episode preview card must leave clear at the bottom so the mini player
    /// (and the tab bar beneath it) stay visible and tappable while browsing.
    private var previewBottomClearance: CGFloat {
        let tabBarSpace = tabBarHeight + 16
        return showMiniPlayer ? tabBarSpace + miniPlayerHeight : tabBarSpace
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if presentationViewModel.previewEpisode != nil {
                Rectangle()
                    .fill(Color.black.opacity(0.45))
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { presentationViewModel.dismissEpisodePreview() }
                    .transition(.opacity)
                    .zIndex(3)
            }

            if showsOverlayDock {
                MiniPlayerView(
                    playerViewModel: playerViewModel,
                    presentationViewModel: presentationViewModel,
                    artworkNamespace: playbackTransitionNamespace
                )
                .martianReadableContent()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { miniPlayerHeight = $0 }
                .padding(.bottom, tabBarHeight + 16)
                .transition(.asymmetric(
                    insertion: .move(edge: .bottom).combined(with: .opacity),
                    removal: .opacity
                ))
                .zIndex(5)
            }

            if let previewEpisode = presentationViewModel.previewEpisode {
                EpisodePreviewView(
                    episode: previewEpisode,
                    playerViewModel: playerViewModel,
                    presentationViewModel: presentationViewModel,
                    bottomClearance: previewBottomClearance
                )
                .martianReadableContent()
                .offset(previewDragOffset)
                .simultaneousGesture(previewDismissGesture)
                .transition(.move(edge: .bottom))
                .zIndex(4)
            }

            if chrome.showsFullScreenPlayer {
                FullScreenPlayerView(
                    playerViewModel: playerViewModel,
                    presentationViewModel: presentationViewModel,
                    onSpeed: { showPlaybackRateDialog = true },
                    onSleep: { showSleepTimerDialog = true },
                    artworkNamespace: playbackTransitionNamespace,
                    isScrubbingProgressBar: $isScrubbingProgressBar
                )
                .transition(.asymmetric(
                    insertion: .move(edge: .bottom).combined(with: .opacity),
                    removal: .opacity
                ))
                .zIndex(20)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.52, dampingFraction: 0.88), value: presentationViewModel.presentationState)
        .animation(reduceMotion ? nil : .spring(response: 0.52, dampingFraction: 0.88), value: presentationViewModel.previewEpisode?.objectID)
    }

    // MARK: - Episode preview dismiss gesture (pull-down)

    private var previewDismissGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($previewDragOffset) { value, state, transaction in
                let h = value.translation.height
                let w = value.translation.width
                guard abs(h) > abs(w) * 1.5 else { return }
                state = CGSize(width: 0, height: max(h, 0))
                transaction.animation = nil
            }
            .onEnded { value in
                let h = value.translation.height
                let w = value.translation.width
                let vy = value.velocity.height
                guard abs(h) > abs(w) else { return }
                // Thresholds scale to the card's own height, not the screen's. The card
                // occupies ~62% of the screen, so screen-relative thresholds would demand
                // a drag most of the card's length before releasing — it feels stuck.
                presentationViewModel.handleEpisodePreviewGestureEnd(
                    offset: h,
                    predictedOffset: value.predictedEndTranslation.height,
                    velocity: vy,
                    screenHeight: screenHeight * EpisodePreviewView.cardHeightRatio
                )
            }
    }
}

extension Notification.Name {
    static let audaraOpenURL = Notification.Name("audaraOpenURL")
}

/// Reads the actual UITabBar height from the UIKit hierarchy and writes it to a binding.
/// Used to position the mini player overlay precisely above the tab bar on all devices.
private struct TabBarHeightReader: UIViewRepresentable {
    @Binding var tabBarHeight: CGFloat

    class Coordinator {
        var didFixLayout = false
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        // Must use Task to defer past the active SwiftUI render pass.
        // DispatchQueue.main.async can execute in the same run-loop tick,
        // causing "setting value during update" crashes (AttributeGraph 3096).
        Task { @MainActor in
            var responder: UIResponder? = uiView
            while let next = responder?.next {
                if let tabBarController = next as? UITabBarController {
                    let tabBar = tabBarController.tabBar
                    let height = tabBar.frame.height
                    if height > 0 {
                        tabBarHeight = height
                    }

                    // Only apply the layout fix once.
                    guard !context.coordinator.didFixLayout else { return }
                    context.coordinator.didFixLayout = true

                    // Re-apply appearance directly to the live tab bar.
                    // AppDelegate sets the proxy before any windows exist;
                    // SwiftUI's TabView can create its UITabBar after that,
                    // so we target the real instance here.
                    let raw = UserDefaults.standard.string(forKey: AppPreferenceKey.accentColor) ?? ""
                    let accent = (AccentColorOption(rawValue: raw) ?? .default).uiColor
                    let appearance = AudaraTabBarAppearance.make(accent: accent)
                    tabBar.standardAppearance = appearance
                    tabBar.scrollEdgeAppearance = appearance

                    // Explicit positioning prevents iOS 27 beta layout drift.
                    tabBar.itemPositioning = .fill

                    // Touch every item to force the tab bar to recalculate
                    // icon/title geometry (workaround for iOS 27 beta).
                    for item in tabBar.items ?? [] {
                        item.imageInsets = .zero
                        item.titlePositionAdjustment = .zero
                    }

                    tabBar.setNeedsLayout()
                    tabBar.layoutIfNeeded()

                    return
                }
                responder = next
            }
        }
    }
}
