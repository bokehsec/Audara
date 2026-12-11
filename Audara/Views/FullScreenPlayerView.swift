import SwiftUI

// MARK: - Full Screen Player Shell
//
// FullScreenPlayerView is intentionally kept as a minimal shell.
// Its body reads NO playerViewModel properties so that @Observable
// tracking on PlayerViewModel never triggers a body re-render here.
// All playerViewModel reads live inside PlayerContentView, which has its
// own SwiftUI identity and re-renders independently.
//
// Scrolling and secondary tools stay inside PlayerContentView; the header, artwork,
// and title accept a pull-down dismissal, keeping scrubbing and browsing independent.

struct FullScreenPlayerView: View {

    @Environment(\.appAccent) private var appAccent

    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    var onSpeed: () -> Void = {}
    var onSleep: () -> Void = {}
    let artworkNamespace: Namespace.ID
    @Binding var isScrubbingProgressBar: Bool
    /// Shown in the wide iPad layout's detail area beside the library rather than over
    /// everything: not modal, so the sidebar and list stay reachable.
    var isEmbeddedInDetail = false

    @State private var isBufferingIndicatorVisible = false
    @State private var bufferingVisibleSince: ContinuousClock.Instant?
    @State private var bufferingShowTask: Task<Void, Never>?
    @State private var bufferingHideTask: Task<Void, Never>?
    @State private var hasRecordedFirstControlTap = false

    private let bufferingShowDelay: Duration = .milliseconds(250)
    private let bufferingMinimumVisibleDuration: Duration = .milliseconds(300)

    var body: some View {
        PlayerContentView(
            playerViewModel: playerViewModel,
            presentationViewModel: presentationViewModel,
            isBufferingIndicatorVisible: $isBufferingIndicatorVisible,
            hasRecordedFirstControlTap: $hasRecordedFirstControlTap,
            isScrubbingProgressBar: $isScrubbingProgressBar,
            artworkNamespace: artworkNamespace,
            onSpeed: onSpeed,
            onSleep: onSleep,
            onDismiss: { presentationViewModel.dismissFullScreenPlayer() },
            isEmbeddedInDetail: isEmbeddedInDetail
        )
        // Full screen spans the display; in the detail area it stays clear of the sidebar.
        .ignoresSafeArea(.container, edges: isEmbeddedInDetail ? [] : .horizontal)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            DispatchQueue.main.async {
                hasRecordedFirstControlTap = false
                presentationViewModel.markPlayerPresentedIfNeeded()
                syncBufferingIndicator(with: playerViewModel.isBuffering)
            }
        }
        .onDisappear {
            hasRecordedFirstControlTap = false
            resetBufferingIndicator()
        }
        .onChange(of: presentationViewModel.showFullScreenPlayer) { _, isPresented in
            DispatchQueue.main.async {
                if !isPresented {
                    resetBufferingIndicator()
                } else {
                    syncBufferingIndicator(with: playerViewModel.isBuffering)
                }
            }
        }
        .onChange(of: playerViewModel.currentPlayable?.playableId) { _, _ in
            DispatchQueue.main.async {
                hasRecordedFirstControlTap = false
                resetBufferingIndicator()
                syncBufferingIndicator(with: playerViewModel.isBuffering)
            }
        }
        .onChange(of: playerViewModel.isBuffering) { _, isBuffering in
            DispatchQueue.main.async {
                syncBufferingIndicator(with: isBuffering)
            }
        }
    }

    // MARK: - Buffering indicator

    private func resetBufferingIndicator() {
        bufferingShowTask?.cancel()
        bufferingHideTask?.cancel()
        bufferingShowTask = nil
        bufferingHideTask = nil
        bufferingVisibleSince = nil
        isBufferingIndicatorVisible = false
    }

    private func syncBufferingIndicator(with isBuffering: Bool) {
        bufferingShowTask?.cancel()
        bufferingHideTask?.cancel()
        bufferingShowTask = nil
        bufferingHideTask = nil

        if isBuffering {
            guard !isBufferingIndicatorVisible else { return }
            bufferingShowTask = Task { @MainActor in
                do { try await Task.sleep(for: bufferingShowDelay) } catch { return }
                guard !Task.isCancelled, playerViewModel.isBuffering else { return }
                bufferingVisibleSince = .now
                withAnimation(.easeOut(duration: 0.16)) { isBufferingIndicatorVisible = true }
                bufferingShowTask = nil
            }
            return
        }

        guard isBufferingIndicatorVisible else { return }
        let remainingDelay: Duration
        if let bufferingVisibleSince {
            let visibleDuration = bufferingVisibleSince.duration(to: .now)
            remainingDelay = visibleDuration < bufferingMinimumVisibleDuration
                ? bufferingMinimumVisibleDuration - visibleDuration
                : .zero
        } else {
            remainingDelay = .zero
        }

        bufferingHideTask = Task { @MainActor in
            if remainingDelay > .zero {
                do { try await Task.sleep(for: remainingDelay) } catch { return }
            }
            guard !Task.isCancelled, !playerViewModel.isBuffering else { return }
            bufferingVisibleSince = nil
            withAnimation(.easeOut(duration: 0.18)) { isBufferingIndicatorVisible = false }
            bufferingHideTask = nil
        }
    }
}

// MARK: - Player Content
//
// Owns player rendering and playerViewModel observation.
// Lives in its own SwiftUI identity so re-renders here never
// propagate back up to FullScreenPlayerView.

private struct PlayerContentView: View {

    var playerViewModel: PlayerViewModel
    @Bindable var presentationViewModel: PlayerPresentationViewModel
    @Binding var isBufferingIndicatorVisible: Bool
    @Binding var hasRecordedFirstControlTap: Bool
    @Binding var isScrubbingProgressBar: Bool
    let artworkNamespace: Namespace.ID
    let onSpeed: () -> Void
    let onSleep: () -> Void
    let onDismiss: () -> Void
    var isEmbeddedInDetail = false

    @Environment(\.colorScheme) private var colorScheme
    @State private var showDetails = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dismissOffset: CGFloat = 0
    @State private var scrollIsAtTop = true
    @State private var dismissStartedAtTop: Bool?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var pendingSeekTime: TimeInterval?
    @State private var pendingSeekResetTask: Task<Void, Never>?

    @AppStorage(AppPreferenceKey.skipForwardInterval) private var storedSkipForward: Double = 15
    @AppStorage(AppPreferenceKey.skipBackwardInterval) private var storedSkipBackward: Double = 15

    private enum LayoutMetrics {
        static let minTapTarget: CGFloat = 44
        static let sideControlSize: CGFloat = 56
        static let playControlSize: CGFloat = 76
    }

    private enum ArtworkPresentationStyle {
        case fill
        case fitted(inset: CGFloat)
    }

    // MARK: Colors

    private var primaryControl: Color { MartianTheme.textPrimary }
    private var secondaryControl: Color { MartianTheme.textSecondary }
    private var playButtonFill: Color { colorScheme == .dark ? .white : MartianTheme.textPrimary }
    private var playGlyph: Color { colorScheme == .dark ? .black : MartianTheme.background }
    private var artworkPlaceholderFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : MartianTheme.surface
    }
    // MARK: Computed

    private var skipForwardSeconds: Int {
        sanitizedInterval(
            playerViewModel.currentPlayable?.playableType.skipForwardInterval ?? storedSkipForward,
            defaultValue: storedSkipForward
        )
    }

    private var skipBackwardSeconds: Int {
        sanitizedInterval(
            playerViewModel.currentPlayable?.playableType.skipBackwardInterval ?? storedSkipBackward,
            defaultValue: storedSkipBackward
        )
    }

    private var detailDateText: String? {
        playerViewModel.miniPlayerPublishedDate.map { Self.episodeDateFormatter.string(from: $0) }
    }

    private var isFavoritePodcastArtwork: Bool { playerViewModel.miniPlayerFavoritePodcast }

    private static let episodeDateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMMM d"; return f
    }()

    private var heroCardStroke: Color {
        MartianTheme.separator.opacity(colorScheme == .dark ? 0.24 : 0.38)
    }

    private var chromeFill: Color {
        MartianTheme.Fill.chrome
    }

    // MARK: Body

    var body: some View {
        GeometryReader { geometry in
            let usesWideLayout = usesLandscapeLayout(for: geometry.size)
            let contentWidth: CGFloat = usesWideLayout ? 1040 : 560
            let availableWidth = min(geometry.size.width - 48, usesWideLayout ? 1040 : 512)
            let artworkSize = usesWideLayout
                ? min(360, min(availableWidth * 0.38, geometry.size.height * 0.6))
                : min(availableWidth, min(geometry.size.height * (dynamicTypeSize.isAccessibilitySize ? 0.14 : 0.36), 340))
            let bottomInset = max(geometry.safeAreaInsets.bottom + 24, 32)
            ZStack(alignment: .top) {
                MartianTheme.background.ignoresSafeArea()
                ScrollView {
                    Group {
                        if usesWideLayout {
                            HStack(alignment: .center, spacing: 40) {
                                artworkSection(size: max(120, artworkSize))
                                    .accessibilityHidden(true)
                                    .simultaneousGesture(dismissGesture)
                                listeningControls
                                    .frame(maxWidth: .infinity)
                            }
                            .frame(minHeight: max(0, geometry.size.height - 64 - bottomInset))
                        } else {
                            VStack(spacing: dynamicTypeSize.isAccessibilitySize ? 10 : 20) {
                                artworkSection(size: max(dynamicTypeSize.isAccessibilitySize ? 88 : 120, artworkSize))
                                    .accessibilityHidden(true)
                                    .simultaneousGesture(dismissGesture)
                                listeningControls
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 64)
                    .padding(.bottom, bottomInset)
                    .frame(maxWidth: contentWidth)
                    .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.hidden)
                // Fitting content must not rubber-band under the pull-down dismissal.
                .scrollBounceBehavior(.basedOnSize)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y <= -geometry.contentInsets.top + 1
                } action: { _, atTop in
                    scrollIsAtTop = atTop
                }
                topBar(geometry: geometry)
                    .martianReadableContent(maximumWidth: contentWidth)
                if playerViewModel.isLoading && playerViewModel.currentPlayable == nil { loadingOverlay }
                AdSkippedBannerHost(playerViewModel: playerViewModel)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 64)
            }
        }
        .background(MartianTheme.background.ignoresSafeArea())
        .offset(y: dismissOffset)
        .accessibilityAddTraits(isEmbeddedInDetail ? [] : .isModal)
        .sheet(isPresented: $showDetails) {
            NavigationStack {
                PlayableDetailsPaneView(
                    playable: playerViewModel.currentPlayable,
                    audiobook: playerViewModel.currentAudiobook,
                    primaryTextColor: primaryControl,
                    secondaryTextColor: secondaryControl
                )
                .navigationTitle("Details")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showDetails = false } } }
                .background(MartianTheme.background)
            }
        }
        .onDisappear { clearPendingSeekState() }
        .onChange(of: playerViewModel.currentPlayable?.playableId) { _, _ in
            clearPendingSeekState()
            showDetails = false
        }
        .overlay {
            PendingSeekTracker(playerViewModel: playerViewModel,
                               pendingSeekTime: $pendingSeekTime,
                               pendingSeekResetTask: $pendingSeekResetTask)
        }
    }

    /// A wide landscape window gains two purposeful columns. Narrow windows and
    /// accessibility text keep the scrollable single-column listening order.
    private func usesLandscapeLayout(for size: CGSize) -> Bool {
        horizontalSizeClass == .regular && size.width >= 900 && size.width > size.height
            && !dynamicTypeSize.isAccessibilitySize
    }

    private var listeningControls: some View {
        VStack(spacing: dynamicTypeSize.isAccessibilitySize ? 10 : 20) {
            titleSection
                .contentShape(Rectangle())
                .simultaneousGesture(dismissGesture)
            progressSection
            controlsSection
            playerTools
        }
    }

    private var playerTools: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: dynamicTypeSize.isAccessibilitySize ? 1 : (playerViewModel.chapters.isEmpty ? 3 : 4)), spacing: 12) {
            toolButton("Speed \(PlayerDisplayText.speedLabel(playerViewModel.playbackRate))", symbol: "gauge.with.dots.needle.50percent", action: onSpeed)
            toolButton(playerViewModel.sleepTimerActive ? "Sleep \(playerViewModel.formattedSleepTimer)" : "Sleep", symbol: "moon.zzz", action: onSleep)
            if !playerViewModel.chapters.isEmpty {
                toolButton(playerViewModel.sectionNavigationTitle, symbol: "list.number") { playerViewModel.showChapterList = true }
            }
            toolButton("Bookmarks", symbol: "bookmark") { playerViewModel.showBookmarks = true }
        }
        .padding(.top, 8)
        .accessibilityElement(children: .contain)
    }

    private func toolButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.footnote.weight(.medium)).multilineTextAlignment(.center)
            }
            .foregroundStyle(MartianTheme.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Top bar

    private func topBar(geometry: GeometryProxy) -> some View {
        HStack {
            Button(action: onDismiss) {
                Image(systemName: "chevron.down").font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Close player")
            .accessibilityIdentifier("player.close")
            Spacer()
            Button { showDetails = true } label: {
                Label("Details", systemImage: "info.circle")
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("player.details")
            Menu {
                Button("Stop Playback", systemImage: "stop.fill") {
                    playerViewModel.stop()
                    presentationViewModel.hideMiniPlayer()
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Playback options")
        }
        .foregroundStyle(MartianTheme.textPrimary)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .background(MartianTheme.background)
        .accessibilitySortPriority(100)
        .simultaneousGesture(dismissGesture(requiresScrollTop: false))
    }

    private var dismissGesture: some Gesture { dismissGesture(requiresScrollTop: true) }

    private func dismissGesture(requiresScrollTop: Bool) -> some Gesture {
        DragGesture(minimumDistance: 20, coordinateSpace: .global)
            .onChanged { value in
                if dismissStartedAtTop == nil {
                    dismissStartedAtTop = !requiresScrollTop || scrollIsAtTop
                }
                guard dismissStartedAtTop == true, !isScrubbingProgressBar,
                      abs(value.translation.height) > abs(value.translation.width) * 1.5 else { return }
                dismissOffset = max(0, value.translation.height)
            }
            .onEnded { value in
                defer { dismissStartedAtTop = nil }
                let downward = value.translation.height > abs(value.translation.width) * 1.5
                if dismissStartedAtTop == true, !isScrubbingProgressBar, downward,
                   value.translation.height > 100 || (value.translation.height > 30 && value.predictedEndTranslation.height > 220) {
                    onDismiss()
                } else {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85)) {
                        dismissOffset = 0
                    }
                }
            }
    }

    // MARK: Artwork

    @ViewBuilder
    private func artworkSection(size artSize: CGFloat) -> some View {
        if let playable = playerViewModel.currentPlayable {
            PlaybackArtworkSurface(
                size: artSize,
                cornerRadius: MartianTheme.Layout.playerHeroCornerRadius,
                backgroundFill: chromeFill,
                strokeColor: heroCardStroke,
                shadowColor: .black.opacity(colorScheme == .dark ? 0.18 : 0.1),
                shadowRadius: 12,
                shadowYOffset: 6
            ) {
                if let uiImage = playerViewModel.artworkImage {
                    artworkImageView(uiImage, artworkSize: artSize)
                } else {
                    Image(systemName: fallbackArtworkSymbol(for: playable))
                        .font(.system(size: 66, weight: .medium))
                        .foregroundColor(primaryControl.opacity(0.6))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(artworkPlaceholderFill)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isFavoritePodcastArtwork {
                    FavoritePodcastBadge(
                        size: min(max(artSize * 0.11, 28), 40),
                        font: .callout.weight(.bold)
                    )
                    .padding(min(max(artSize * 0.055, 10), 18))
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let episode = playable as? Episode {
                    AdSkipPlayerBadge(episodeID: episode.id, size: min(max(artSize * 0.1, 26), 36))
                        .padding(min(max(artSize * 0.055, 10), 18))
                }
            }
            // Only morph from the mini player's artwork when that is settled on screen;
            // otherwise use a private id so there is no half-animated source to match.
            .matchedGeometryEffect(
                id: presentationViewModel.artworkTransitionEnabled ? "playbackArtwork" : "playbackArtwork.unmatched",
                in: artworkNamespace
            )
        }
    }

    @ViewBuilder
    private func artworkImageView(_ uiImage: UIImage, artworkSize: CGFloat) -> some View {
        switch artworkPresentationStyle(for: uiImage, artworkSize: artworkSize) {
        case .fill:
            Image(uiImage: uiImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .fitted(let inset):
            Image(uiImage: uiImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(inset)
        }
    }

    // MARK: Title

    private var titleSection: some View {
        PlaybackIdentityBlock(
            title: playerViewModel.miniPlayerTitle,
            subtitle: PlayerDisplayText.subtitle(
                author: playerViewModel.currentPlayable?.playableAuthor,
                fallback: playerViewModel.miniPlayerSecondaryLabel
            ),
            alignment: .leading,
            textAlignment: .leading,
            titleFont: .title2.weight(.semibold),
            titleColor: primaryControl,
            subtitleFont: .subheadline.weight(.medium),
            subtitleColor: secondaryControl.opacity(0.92),
            titleLineLimit: dynamicTypeSize.isAccessibilitySize ? 3 : nil,
            titleMinimumScaleFactor: 1,
            topContent: {
                if let detailDateText {
                    Text(detailDateText)
                        .font(.caption.weight(.medium))
                        .foregroundColor(secondaryControl.opacity(0.85))
                        .accessibilityLabel("Published \(detailDateText)")
                }
            },
            bottomContent: {
                let idx = playerViewModel.currentChapterIndex
                if !playerViewModel.chapters.isEmpty,
                   idx >= 0, idx < playerViewModel.chapters.count,
                   let detail = PlayerDisplayText.sectionDetail(
                    kindLabel: playerViewModel.currentPlaybackSection.kind.rawValue,
                    index: idx,
                    count: playerViewModel.chapters.count,
                    title: playerViewModel.chapters[idx].title
                   ) {
                    Text(detail)
                        .font(.caption.weight(.medium))
                        .foregroundColor(secondaryControl.opacity(0.75))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(detail)
                }
            }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilitySortPriority(90)
    }

    // MARK: Progress

    private var progressSection: some View {
        PlayerProgressSection(
            playerViewModel: playerViewModel,
            pendingSeekTime: $pendingSeekTime,
            pendingSeekResetTask: $pendingSeekResetTask,
            isBufferingIndicatorVisible: $isBufferingIndicatorVisible,
            isScrubbingProgressBar: $isScrubbingProgressBar,
            revealProgress: true
        )
    }

    private func clearPendingSeekState() {
        pendingSeekResetTask?.cancel()
        pendingSeekResetTask = nil
        pendingSeekTime = nil
    }

    @ViewBuilder
    private var loadingOverlay: some View {
        VStack(spacing: 16) {
            ProgressView()
                .scaleEffect(1.2)
                .tint(primaryControl)
            Text("Opening…")
                .font(.caption.weight(.medium))
                .foregroundColor(secondaryControl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.6).ignoresSafeArea())
        .overlay(alignment: .bottom) {
            Button("Cancel") {
                onDismiss()
            }
            .font(.subheadline.weight(.medium))
            .foregroundColor(secondaryControl)
            .padding(.bottom, 60)
        }
    }

    // MARK: Controls

    private var controlsSection: some View {
        HStack(spacing: 22) {
            controlButton(
                icon: skipSymbol(forward: false, seconds: skipBackwardSeconds),
                accessibilityLabel: "Skip backward \(skipBackwardSeconds) seconds"
            ) {
                recordFirstControlTapIfNeeded()
                let id = PerformanceLogger.shared.startInteraction(.skipBackward)
                PerformanceLogger.shared.recordStage(id, stageName: "button_tap")
                playerViewModel.skipBackward(interactionId: id)
            }

            Button {
                recordFirstControlTapIfNeeded()
                let id = PerformanceLogger.shared.startInteraction(
                    playerViewModel.isPlaying ? .pauseButton : .playButton,
                    metadata: ["audiobook": playerViewModel.currentAudiobook?.title ?? "unknown"]
                )
                PerformanceLogger.shared.recordStage(id, stageName: "button_tap")
                if playerViewModel.isPlaying {
                    PerformanceLogger.shared.markPodcastStartupPauseRequested(
                        for: playerViewModel.currentPlayable?.playableId
                    )
                    playerViewModel.pause(interactionId: id)
                } else {
                    playerViewModel.play(interactionId: id)
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(playButtonFill)
                        .frame(width: LayoutMetrics.playControlSize, height: LayoutMetrics.playControlSize)
                        .shadow(color: .black.opacity(0.3), radius: 16, x: 0, y: 8)
                    if playerViewModel.isBuffering {
                        ProgressView()
                            .controlSize(.large)
                            .tint(playGlyph)
                            .frame(width: 44, height: 44)
                    } else {
                        MartianSymbolIcon(
                            systemName: playerViewModel.isPlaying ? "pause.fill" : "play.fill",
                            role: .playerControl,
                            tint: playGlyph
                        )
                            .offset(x: playerViewModel.isPlaying ? 0 : 3)
                    }
                }
                .frame(minWidth: LayoutMetrics.minTapTarget, minHeight: LayoutMetrics.minTapTarget)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playerViewModel.isPlaying ? "Pause playback" : "Play")
            .accessibilityValue(playerViewModel.isBuffering ? "Loading" : "")
            .accessibilityHint("Double tap to \(playerViewModel.isPlaying ? "pause" : "resume")")

            controlButton(
                icon: skipSymbol(forward: true, seconds: skipForwardSeconds),
                accessibilityLabel: "Skip forward \(skipForwardSeconds) seconds"
            ) {
                recordFirstControlTapIfNeeded()
                let id = PerformanceLogger.shared.startInteraction(.skipForward)
                PerformanceLogger.shared.recordStage(id, stageName: "button_tap")
                playerViewModel.skipForward(interactionId: id)
            }
        }
        .matchedGeometryEffect(id: "playbackPrimaryAction", in: artworkNamespace)
        .accessibilitySortPriority(70)
    }

    private func controlButton(icon: String, accessibilityLabel: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(MartianTheme.Fill.picker.opacity(0.12))
                    .frame(width: LayoutMetrics.sideControlSize, height: LayoutMetrics.sideControlSize)
                    .overlay(Circle().stroke(MartianTheme.separator.opacity(0.18), lineWidth: 0.8))
                MartianSymbolIcon(systemName: icon, role: .playerControl, tint: primaryControl.opacity(0.9))
                    .frame(width: LayoutMetrics.minTapTarget, height: LayoutMetrics.minTapTarget)
            }
            .frame(width: LayoutMetrics.sideControlSize, height: LayoutMetrics.sideControlSize)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Double tap to seek")
    }

    // MARK: Helpers

    private func skipSymbol(forward: Bool, seconds: Int) -> String {
        let supported: Set<Int> = [5, 10, 15, 30, 45, 60]
        if supported.contains(seconds) {
            return "\(forward ? "goforward" : "gobackward").\(seconds)"
        }
        return forward ? "goforward" : "gobackward"
    }

    private func sanitizedInterval(_ value: Double, defaultValue: TimeInterval) -> Int {
        let rounded = Int(value.rounded())
        return rounded > 0 ? rounded : Int(defaultValue)
    }

    private func recordFirstControlTapIfNeeded() {
        guard !hasRecordedFirstControlTap else { return }
        guard playerViewModel.currentPlayable != nil else { return }
        hasRecordedFirstControlTap = true
        PerformanceLogger.shared.recordStage(
            presentationViewModel.activeInteractionId,
            stageName: "first_control_tap"
        )
    }

    private func fallbackArtworkSymbol(for playable: Playable) -> String {
        switch playable.playableType {
        case .podcastEpisode: return "mic.fill"
        case .audiobook: return "book.fill"
        }
    }

    private func artworkPresentationStyle(for image: UIImage, artworkSize: CGFloat) -> ArtworkPresentationStyle {
        let aspectRatio = image.size.height > 0 ? image.size.width / image.size.height : 1
        if aspectRatio >= 0.9 && aspectRatio <= 1.1 {
            return .fill
        }

        let inset = min(max(artworkSize * 0.06, 12), 24)
        return .fitted(inset: inset)
    }

}

// MARK: - Pending Seek Tracker
//
// Isolates the .onChange(of: currentTime) dependency so that
// PlayerContentView.body does not track currentTime and re-render at 2Hz.
// Only this zero-size view re-renders on progress ticks.

private struct PendingSeekTracker: View {
    var playerViewModel: PlayerViewModel
    @Binding var pendingSeekTime: TimeInterval?
    @Binding var pendingSeekResetTask: Task<Void, Never>?

    var body: some View {
        Color.clear
            .onChange(of: playerViewModel.currentTime) { _, newTime in
                guard let pendingSeekTime else { return }
                if abs(newTime - pendingSeekTime) <= 1.0 {
                    clearPendingSeekState()
                }
            }
    }

    private func clearPendingSeekState() {
        pendingSeekResetTask?.cancel()
        pendingSeekResetTask = nil
        pendingSeekTime = nil
    }
}

// MARK: - Player Progress Section
//
// Owns the progress slider, time labels, and buffering overlay.
// Reads high-frequency properties (progress, formattedCurrentTime,
// formattedTimeRemaining) so only this subview re-renders at 2Hz.

private struct PlayerProgressSection: View {
    var playerViewModel: PlayerViewModel
    @Binding var pendingSeekTime: TimeInterval?
    @Binding var pendingSeekResetTask: Task<Void, Never>?
    @Binding var isBufferingIndicatorVisible: Bool
    @Binding var isScrubbingProgressBar: Bool
    var revealProgress: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var secondaryControl: Color { MartianTheme.textSecondary }
    private var primaryControl: Color { MartianTheme.textPrimary }

    @State private var scrubSection: PlaybackSection?
    @State private var scrubPlayableID: UUID?

    private var displaySection: PlaybackSection { scrubSection ?? playerViewModel.currentPlaybackSection }
    private var displayTime: TimeInterval { pendingSeekTime ?? playerViewModel.currentTime }
    private var displaySliderProgress: Double { displaySection.progress(at: displayTime) }

    var body: some View {
        VStack(spacing: 6) {
            AudioProgressSlider(
                progress: displaySliderProgress,
                duration: displaySection.duration,
                formatTime: { playerViewModel.formatTime($0) },
                onSeek: { progress in
                    guard displaySection.duration > 0,
                          scrubPlayableID == nil || scrubPlayableID == playerViewModel.currentPlayable?.playableId else { return }
                    let seekTime = displaySection.absoluteTime(forProgress: progress)
                    pendingSeekTime = seekTime
                    armPendingSeekReset(for: seekTime)
                    playerViewModel.seek(to: seekTime, userInitiated: true)
                },
                onScrubbingChanged: { scrubbing in
                    if scrubbing && scrubSection == nil {
                        scrubSection = playerViewModel.currentPlaybackSection
                        scrubPlayableID = playerViewModel.currentPlayable?.playableId
                    } else if !scrubbing {
                        scrubSection = nil
                        scrubPlayableID = nil
                    }
                    isScrubbingProgressBar = scrubbing
                },
                accessibilityScope: playerViewModel.currentAudiobook == nil ? "Playback position" : "\(displaySection.kind.rawValue) position",
                adRanges: playerViewModel.currentAudiobook == nil ? playerViewModel.adSkipRanges : []
            )
            .overlay(alignment: .top) {
                bufferingOverlay.offset(y: -18)
            }

            HStack(alignment: .firstTextBaseline) {
                Text(playerViewModel.formatTime(displaySection.elapsed(at: displayTime)))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundColor(secondaryControl)
                Spacer()
                Text("-\(playerViewModel.formatTime(displaySection.duration - displaySection.elapsed(at: displayTime)))")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundColor(secondaryControl)
            }
            if playerViewModel.currentAudiobook != nil {
                Text("Book \(Int(playerViewModel.progress * 100))% · \(playerViewModel.formattedTimeRemaining) remaining")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundColor(secondaryControl)
            }
        }
        .onChange(of: playerViewModel.currentPlayable?.playableId) { _, _ in
            pendingSeekTime = nil
            pendingSeekResetTask?.cancel()
            // Keep a running drag's identity until release so it cannot seek the new book.
        }
        .opacity(revealProgress ? 1 : 0.01)
        .offset(y: revealProgress ? 0 : 16)
        .accessibilitySortPriority(80)
    }

    private func armPendingSeekReset(for seekTime: TimeInterval) {
        pendingSeekResetTask?.cancel()
        pendingSeekResetTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1500))
            } catch {
                return
            }

            guard !Task.isCancelled else { return }
            guard let pendingSeekTime else { return }
            if abs(pendingSeekTime - seekTime) <= 0.1 {
                self.pendingSeekTime = nil
            }
            pendingSeekResetTask = nil
        }
    }

    @ViewBuilder
    private var bufferingOverlay: some View {
        if isBufferingIndicatorVisible {
            HStack(spacing: 8) {
                ProgressView()
                    .scaleEffect(0.75)
                Text("Buffering...")
                    .font(.caption.weight(.medium))
                    .foregroundColor(primaryControl)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(MartianTheme.Fill.chrome)
            )
            .overlay(
                Capsule()
                    .stroke(MartianTheme.separator.opacity(colorScheme == .dark ? 0.22 : 0.28), lineWidth: 0.8)
            )
            .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 4)
            .transition(.opacity)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Buffering")
            .accessibilityHint("Playback is waiting for more audio data")
        }
    }
}

 struct PlaybackAtmosphereBackground: View {
    let image: UIImage?
    var emphasis: Double = 1.0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appAccent) private var appAccent

    var body: some View {
        MartianTheme.blurredArtworkBackground(image: image, emphasis: emphasis, colorScheme: colorScheme, accent: appAccent)
    }
}

struct PlaybackArtworkSurface<Content: View>: View {
    let size: CGFloat
    let cornerRadius: CGFloat
    let backgroundFill: Color
    let strokeColor: Color
    let shadowColor: Color
    let shadowRadius: CGFloat
    let shadowYOffset: CGFloat
    let content: Content

    init(
        size: CGFloat,
        cornerRadius: CGFloat,
        backgroundFill: Color,
        strokeColor: Color,
        shadowColor: Color,
        shadowRadius: CGFloat,
        shadowYOffset: CGFloat,
        @ViewBuilder content: () -> Content
    ) {
        self.size = size
        self.cornerRadius = cornerRadius
        self.backgroundFill = backgroundFill
        self.strokeColor = strokeColor
        self.shadowColor = shadowColor
        self.shadowRadius = shadowRadius
        self.shadowYOffset = shadowYOffset
        self.content = content()
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(backgroundFill)

            content
        }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(strokeColor, lineWidth: 0.8)
            )
            .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: shadowYOffset)
    }
}

struct PlaybackIdentityBlock<TopContent: View, BottomContent: View>: View {
    let title: String
    let subtitle: String?
    let alignment: HorizontalAlignment
    let textAlignment: TextAlignment
    let titleFont: Font
    let titleColor: Color
    let subtitleFont: Font
    let subtitleColor: Color
    let titleLineLimit: Int?
    let titleMinimumScaleFactor: CGFloat
    let topContent: TopContent
    let bottomContent: BottomContent

    init(
        title: String,
        subtitle: String?,
        alignment: HorizontalAlignment,
        textAlignment: TextAlignment,
        titleFont: Font,
        titleColor: Color,
        subtitleFont: Font,
        subtitleColor: Color,
        titleLineLimit: Int? = 2,
        titleMinimumScaleFactor: CGFloat = 1.0,
        @ViewBuilder topContent: () -> TopContent,
        @ViewBuilder bottomContent: () -> BottomContent
    ) {
        self.title = title
        self.subtitle = subtitle
        self.alignment = alignment
        self.textAlignment = textAlignment
        self.titleFont = titleFont
        self.titleColor = titleColor
        self.subtitleFont = subtitleFont
        self.subtitleColor = subtitleColor
        self.titleLineLimit = titleLineLimit
        self.titleMinimumScaleFactor = titleMinimumScaleFactor
        self.topContent = topContent()
        self.bottomContent = bottomContent()
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 6) {
            topContent

            Text(title)
                .font(titleFont)
                .foregroundColor(titleColor)
                .lineLimit(titleLineLimit)
                .minimumScaleFactor(titleMinimumScaleFactor)
                .multilineTextAlignment(textAlignment)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(subtitleFont)
                    .foregroundColor(subtitleColor)
                    .lineLimit(1)
                    .multilineTextAlignment(textAlignment)
            }

            bottomContent
        }
    }
}

// MARK: - Details Pane View

struct PlayableDetailsPaneView: View {
    let playable: Playable?
    let audiobook: Audiobook?
    let primaryTextColor: Color
    let secondaryTextColor: Color
    @Environment(\.appAccent) private var appAccent
    @State private var snapshot: DetailsSnapshot?
    @State private var parsedDescription: AttributedString?

    private struct DetailRow: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }
    private struct DetailsSnapshot {
        let title: String
        let author: String
        let description: String
        let isEpisode: Bool
        let rows: [DetailRow]
    }

    var body: some View {
        ScrollView {
            if let snapshot {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(snapshot.title).font(.title2.bold()).foregroundStyle(primaryTextColor)
                        if !snapshot.author.isEmpty {
                            Text(snapshot.author).font(.title3).foregroundStyle(secondaryTextColor)
                        }
                    }
                    if !snapshot.description.isEmpty {
                        Divider()
                        Text(snapshot.isEpisode ? "Show Notes" : "About").font(.headline)
                        if let parsedDescription {
                            Text(parsedDescription).lineSpacing(5).textSelection(.enabled)
                        } else {
                            Text(snapshot.description).lineSpacing(5).foregroundStyle(primaryTextColor)
                        }
                    }
                    Divider()
                    Text("Information").font(.headline)
                    ForEach(snapshot.rows) { row in
                        MetadataRow(label: row.label, value: row.value,
                                    primaryTextColor: primaryTextColor, secondaryTextColor: secondaryTextColor)
                    }
                }
                .padding(20)
            } else {
                ProgressView().padding()
            }
        }
        .task(id: playable?.playableId) { await captureDetails() }
    }

    /// All managed-object and relationship access happens once on presentation, outside rendering.
    @MainActor
    private func captureDetails() async {
        guard let playable else { snapshot = nil; return }
        let episode = playable as? Episode
        let description = (episode?.value(forKey: "desc") as? String ?? playable.playableSubtitle ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = playable.playableDuration
        let time = playable.playableCurrentTime
        var rows = [
            DetailRow(label: "Type", value: playable.playableType.rawValue),
            DetailRow(label: "Duration", value: formatDuration(duration)),
            DetailRow(label: "Progress", value: duration.isFinite && duration > 0 && time.isFinite
                      ? String(format: "%.0f%%", min(max(time / duration, 0), 1) * 100) : "0%")
        ]
        if let episode {
            if let title = episode.podcast?.title, !title.isEmpty { rows.append(.init(label: "Podcast", value: title)) }
            if let published = episode.pubDate { rows.append(.init(label: "Published", value: formatDate(published))) }
            rows.append(.init(label: "Downloaded", value: episode.localFileURL != nil ? "Yes" : "No"))
            if let date = episode.playedDate { rows.append(.init(label: "Last Played", value: formatDate(date))) }
        }
        if let audiobook {
            if let date = audiobook.dateAdded { rows.append(.init(label: "Date Added", value: formatDate(date))) }
            if let date = audiobook.lastPlayedDate { rows.append(.init(label: "Last Played", value: formatDate(date))) }
        }
        snapshot = DetailsSnapshot(title: playable.playableTitle, author: playable.playableAuthor ?? "",
                                   description: description, isEpisode: episode != nil, rows: rows)
        parsedDescription = nil
        guard !description.isEmpty else { return }
        let linkColor = appAccent
        let textColor = primaryTextColor
        let attributed = await Task.detached(priority: .userInitiated) {
            var attributed = description.htmlToAttributedString(pointSize: 16)
            for run in Array(attributed.runs) {
                attributed[run.range].foregroundColor = attributed[run.range].link != nil ? linkColor : textColor
                if attributed[run.range].link != nil { attributed[run.range].underlineStyle = .single }
            }
            return attributed
        }.value
        guard !Task.isCancelled else { return }
        parsedDescription = attributed
    }

    private func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max / 2) else { return "Unavailable" }
        let hours = Int(seconds) / 3600
        let minutes = Int(seconds) / 60 % 60
        return hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
    }
    private func formatDate(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .omitted) }
}

struct MetadataRow: View {
    let label: String
    let value: String
    var primaryTextColor: Color = MartianTheme.textPrimary
    var secondaryTextColor: Color = MartianTheme.textSecondary

    var body: some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundColor(secondaryTextColor)
            Spacer()
            Text(value)
                .font(.subheadline.weight(.medium))
                .foregroundColor(primaryTextColor)
        }
    }
}


// MARK: - Player text rules and speed sheet

/// Pure display rules for the player, kept free of view state so they are unit-testable.
enum PlayerDisplayText {
    /// Speeds the audio engine honours (it clamps to 0.5...2.0), in ascending order.
    static let speedPresets: [Float] = [0.5, 0.75, 0.8, 1.0, 1.1, 1.2, 1.25, 1.5, 1.75, 2.0]

    /// "1×", "1.25×", "0.8×" - always the multiplication sign, never the letter x.
    static func speedLabel(_ rate: Float, locale: Locale = .current) -> String {
        let number = Double(rate).formatted(.number.precision(.fractionLength(0...2)).locale(locale))
        return "\(number)×"
    }

    static func isCurrentSpeed(_ preset: Float, current: Float) -> Bool {
        abs(preset - current) < 0.005
    }

    /// The author when one is known; otherwise the generic fallback ("Audiobook", the show name, ...).
    static func subtitle(author: String?, fallback: String) -> String {
        let trimmed = author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? fallback : trimmed
    }

    /// True for generated names such as "Segment 1" or "Chapter 3".
    static func isGenericSectionTitle(_ title: String) -> Bool {
        title.range(of: #"^(?:Segment|Chapter|Playback|Part)\s+\d+$"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The line under the title: "Chapter 2 of 12 · The Storm", "Segment 2 of 5", or nil when
    /// there is nothing worth saying (a single-file book whose only section is "Segment 1").
    static func sectionDetail(kindLabel: String, index: Int, count: Int, title: String?) -> String? {
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasRealTitle = !name.isEmpty && !isGenericSectionTitle(name)
        if count <= 1 { return hasRealTitle ? name : nil }
        let position = "\(kindLabel) \(index + 1) of \(count)"
        return hasRealTitle ? "\(position) · \(name)" : position
    }
}

/// Playback speed choices with the current one ticked. Replaces the old action sheet, which
/// could not show a checkmark and used "x" where the rest of the player uses "×".
struct PlaybackSpeedSheet: View {
    var playerViewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var appAccent

    var body: some View {
        NavigationStack {
            List(PlayerDisplayText.speedPresets, id: \.self) { preset in
                let isCurrent = PlayerDisplayText.isCurrentSpeed(preset, current: playerViewModel.playbackRate)
                Button {
                    playerViewModel.setPlaybackRate(preset)
                    dismiss()
                } label: {
                    HStack {
                        Text(PlayerDisplayText.speedLabel(preset))
                            .foregroundStyle(MartianTheme.textPrimary)
                        Spacer()
                        if isCurrent {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(appAccent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .martianListRow()
                .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
            }
            .navigationTitle("Playback Speed")
            .navigationBarTitleDisplayMode(.inline)
            .martianListStyle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .environment(\.miniPlayerClearance, 0)
        .presentationDetents([.medium, .large])
    }
}
