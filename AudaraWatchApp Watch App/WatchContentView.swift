import SwiftUI
import WatchKit
import WatchConnectivity

extension WKInterfaceDevice {
    var sizeCategory: WatchSizeCategory {
        let bounds = screenBounds
        if bounds.height <= 170 { return .compact }
        if bounds.height <= 200 { return .medium }
        return .large
    }
}

enum WatchSizeCategory {
    case compact, medium, large
}

// Removed legacy WatchViewState; navigation now uses TabView pages.

struct WatchContentView: View {
    @Environment(\.appAccent) private var appAccent
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @StateObject private var watchViewModel = WatchViewModel()
    @StateObject private var router = WatchRouter()
    @State private var selectedTab = 1 // Default to player
    @State private var showSourceChooser = false
    @State private var isPlayerTabVisible = false
    @State private var idleReturnWork: DispatchWorkItem?
    @State private var heartbeatTimer: Timer?
    @State private var hasActivatedChapterPage = false
    @State private var volumeFocusRequest = 0
    /// Mirrors `audioManager.isLoading`, which this view can't observe directly (the view model
    /// doesn't republish it). Kept in sync by the `onReceive` below.
    @State private var isLocalAudioLoading = false
    // Crown focus is now managed by WKInterfaceVolumeControl via view.focus()
    // No custom FocusState needed

     // Scaled metrics adapt to Dynamic Type and different watch sizes
     @ScaledMetric(relativeTo: .title2) private var ringBase: CGFloat = 140
     @ScaledMetric(relativeTo: .title) private var centerIconBase: CGFloat = 38
     @ScaledMetric(relativeTo: .title3) private var skipIconBase: CGFloat = 24
     @ScaledMetric(relativeTo: .title3) private var ringLineWidth: CGFloat = 14

     // Ensure outside skip buttons fit alongside the ring on all watch sizes
     private var controlDiameter: CGFloat {
         switch deviceSizeCategory {
             case .compact: return min(ringBase, 110)
             case .medium:  return min(ringBase, 128)
             case .large:   return min(ringBase, 140)
         }
     }

     private var controlCenterSize: CGFloat {
         switch deviceSizeCategory {
             case .compact: return min(centerIconBase, 30)
             case .medium:  return min(centerIconBase, 34)
             case .large:   return centerIconBase
         }
     }

     private var controlSkipSize: CGFloat {
         switch deviceSizeCategory {
             case .compact: return min(skipIconBase, 22)
             case .medium:  return min(skipIconBase, 24)
             case .large:   return max(skipIconBase, 24)
         }
     }

     private var deviceSizeCategory: WatchSizeCategory {
         WKInterfaceDevice.current().sizeCategory
     }

     var body: some View {
        rootStackWithObservers
    }

    private var rootStack: some View {
        NavigationStack(path: $router.path) {
            sourceHomeView
                .navigationDestination(for: WatchRoute.self) { route in
                    destinationView(for: route)
                }
        }
        .environmentObject(router)
        .sheet(isPresented: $showSourceChooser) {
            sourceChooserSheet
        }
    }

    // Split into two computed properties so the compiler can type-check each chain independently.
    // This avoids "expression too complex" errors that occur with 12+ chained modifiers.
    private var rootStackWithObservers: some View {
        rootStackWithChangeObservers
            .onChange(of: watchViewModel.isPlaying) { _oldPlaying, isPlaying in
                guard scenePhase == .active,
                      isPlaying,
                      router.path.isEmpty else { return }
                guard watchViewModel.mode == .remote || watchViewModel.isConnected else { return }
                router.showPlayer()
                selectedTab = 1

            }
            .onChange(of: watchViewModel.audiobookPlaybackDidFinish) { _old, _new in
                if router.isShowingPlayer { router.dismissPlayerAfterCompletion() }
            }
            .onChange(of: watchViewModel.episodePlaybackDidFinish) { _old, _new in
                if router.isShowingPlayer { router.dismissPlayerAfterCompletion() }
            }
            .onChange(of: scenePhase) { _oldPhase, newPhase in
                Log.info("🎬 SCENE PHASE CHANGE: \(String(describing: newPhase))")
                if newPhase == .active {
                    handleAppBecameActive()
                    // Returning to the app is user activity — restart the idle window from now.
                    noteActivityForIdleReturn()
                    startHeartbeatTimer()
                    requestVolumeControlFocus(reason: "sceneActive")
                } else {
                    watchViewModel.dropHeldTransport(revert: true, announce: false)
                    cancelIdleReturn()
                    stopHeartbeatTimer()
                }

            }
            .onAppear {
                watchViewModel.startWatchConnectivity()
                handleAppBecameActive()
                normalizeSelectedTabIfNeeded()
                scheduleIdleReturnIfNeeded()
                startHeartbeatTimer()
                requestVolumeControlFocus(reason: "rootAppear")
                #if DEBUG
                applyUITestPlayerFixtureIfRequested()
                #endif

            }
            .onDisappear {
                isPlayerTabVisible = false
                cancelIdleReturn()
                stopHeartbeatTimer()
                logDisplayState(reason: "viewDisappear")

            }
    }

    private var rootStackWithChangeObservers: some View {
        rootStack
            .onChange(of: selectedTab) { _oldVal, newVal in
                if newVal == 2 { hasActivatedChapterPage = true }
                normalizeSelectedTabIfNeeded()
                logPlayerUIState(reason: "selectedTab:\(newVal)")
                requestVolumeControlFocus(reason: "selectedTab:\(newVal)")

            }
            .onChange(of: router.path) { _oldPath, newPath in
                logDisplayState(reason: "routePathChanged")
                logPlayerUIState(reason: "routePathChanged")

                // Navigating *is* user activity. Without this, browsing the library while audio
                // plays registered as idle and the auto-return interrupted the user mid-browse.
                //
                // Landing on the player is excluded: it is where the auto-return itself navigates
                // to, and counting that as activity would let the auto-return refresh the idle
                // timestamp on its way out. Arriving at the player also needs no deadline — there
                // is nothing to return to — so `scheduleIdleReturnIfNeeded` would cancel and skip
                // regardless. Reaching the player by hand is still recorded by the tap/button
                // handlers that drove the navigation.
                if newPath.last == .player {
                    cancelIdleReturn()
                } else {
                    noteActivityForIdleReturn()
                }
                requestVolumeControlFocus(reason: "routePathChanged:\(String(describing: newPath.last))")
            }
            .onChange(of: watchViewModel.currentAudiobook?.id) { _old, _new in
                normalizeSelectedTabIfNeeded()
            }
            .onChange(of: watchViewModel.currentEpisode?.id) { _old, _new in
                normalizeSelectedTabIfNeeded()
            }
            .onChange(of: watchViewModel.remoteContentType) { _old, _new in
                normalizeSelectedTabIfNeeded()
            }
            .onChange(of: watchViewModel.mode) { _oldMode, newMode in
                requestVolumeControlFocus(reason: "mode:\(newMode.rawValue)")
            }
            .onChange(of: isLuminanceReduced) { _oldValue, newValue in
                Log.info("🌓 LUMINANCE CHANGE: isLuminanceReduced=\(newValue)")
                logPlayerUIState(reason: "luminanceReduced:\(newValue)")
                requestVolumeControlFocus(reason: "luminanceReduced:\(newValue)")

            }
            .onChange(of: isAudioPlaying) { _oldPlaying, isPlaying in
                logPlayerUIState(reason: "isAudioPlaying:\(isPlaying)")
                // Starting playback opens the idle window; pausing closes it (and cancels any
                // pending return, so a paused user is never pulled back to the player).
                if isPlaying {
                    scheduleIdleReturnIfNeeded()
                } else {
                    cancelIdleReturn()
                }
            }
            .onReceive(watchViewModel.audioManager.$isLoading.removeDuplicates()) { isLoading in
                guard isLoading != isLocalAudioLoading else { return }
                isLocalAudioLoading = isLoading
                logPlayerUIState(reason: "audioLoading:\(isLoading)")
                requestVolumeControlFocus(reason: "audioLoading:\(isLoading)")
            }
    }

    private var playerView: some View {
        VStack(spacing: 2) {
             PlayerHeaderView(
                 watchViewModel: watchViewModel,
                 title: headerTitle,
                 isSyncing: watchViewModel.isSyncing,
                 syncProgress: computedSyncProgress,
                 onBack: {
                     logPlayerUIState(reason: "backTappedBeforePop")
                     watchViewModel.suppressAutoRemoteTemporarily()
                     router.pop()
                 },
                 onOpenSourceMenu: {
                     logPlayerUIState(reason: "sourceMenuTapped")
                     watchViewModel.suppressAutoRemoteTemporarily()
                     showSourceChooser = true
                 },
                 onOpenDiagnostics: {
                     logPlayerUIState(reason: "diagnosticsTapped")
                     router.showDiagnostics()
                 }
             )

             if watchViewModel.localFilesAvailableOffline && watchViewModel.mode == .remote {
                 Button(action: {
                     logPlayerUIState(reason: "switchToLocalPlaybackTapped")
                     watchViewModel.switchToLocalPlaybackIfAvailable()
                 }) {
                     ViewThatFits(in: .horizontal) {
                         HStack(spacing: 6) {
                             Image(systemName: "applewatch")
                             Text("iPhone unavailable")
                             Spacer(minLength: 4)
                             Text("Play on Watch").bold()
                         }
                         HStack(spacing: 6) {
                             Image(systemName: "applewatch")
                             Text("Play on Watch").bold()
                         }
                         .frame(maxWidth: .infinity)
                     }
                     .lineLimit(1)
                     .font(.caption2)
                     .foregroundColor(.white)
                     .padding(.horizontal, 8)
                     .padding(.vertical, 5)
                     .background(Color.orange.opacity(0.95))
                     .clipShape(Capsule())
                 }
                 .buttonStyle(.plain)
                 .accessibilityLabel("iPhone unavailable. Play on Watch")
                 .padding(.horizontal, 8)
                 .padding(.top, 2)
             }

             if let inlineStatus = inlineSyncStatusMessage {
                 Text(inlineStatus)
                     .font(.caption2)
                     .foregroundColor(.secondary)
                     .multilineTextAlignment(.center)
                     .lineLimit(2)
                     .padding(.horizontal, 8)
                     .padding(.top, 2)
             }

            GeometryReader { geo in
                let pageCount = hasAudiobookNavigationPage ? 3 : 2
                ZStack {
                    WatchBookmarkView(
                        watchViewModel: watchViewModel,
                        audioManager: watchViewModel.audioManager,
                        onSeek: { selectedTab = 1 }
                    )
                    .frame(width: geo.size.width, height: geo.size.height)
                    .offset(x: pageOffset(for: 0, width: geo.size.width))
                    .disabled(selectedTab != 0)
                    .allowsHitTesting(selectedTab == 0)
                    .accessibilityHidden(selectedTab != 0)

                    VStack(spacing: 0) {
                        playerContentView
                        Spacer(minLength: 0)
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                    .offset(x: pageOffset(for: 1, width: geo.size.width))
                    .onAppear {
                        isPlayerTabVisible = true
                        logDisplayState(reason: "playerTabAppear")
                        requestVolumeControlFocus(reason: "playerTabAppear")

                    }
                    .onDisappear {
                        isPlayerTabVisible = false
                        logDisplayState(reason: "playerTabDisappear")

                    }

                    if hasAudiobookNavigationPage && hasActivatedChapterPage {
                        WatchChapterView(
                            watchViewModel: watchViewModel,
                            audioManager: watchViewModel.audioManager,
                            onDone: {},
                            onBack: nil,
                            onSwipeBack: {
                                watchViewModel.recordUserInteraction()
                                withAnimation(.easeInOut(duration: 0.2)) { selectedTab = 1 }
                            },
                            showHeader: false
                        )
                        .frame(width: geo.size.width, height: geo.size.height)
                        .offset(x: pageOffset(for: 2, width: geo.size.width))
                        .disabled(selectedTab != 2)
                        .allowsHitTesting(selectedTab == 2)
                        .accessibilityHidden(selectedTab != 2)
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 20, coordinateSpace: .local)
                        .onEnded { value in
                            watchViewModel.recordUserInteraction()
                            let threshold = geo.size.width * 0.3
                            if value.translation.width < -threshold {
                                let next = min(selectedTab + 1, pageCount - 1)
                                withAnimation(.easeInOut(duration: 0.2)) { selectedTab = next }
                            } else if value.translation.width > threshold {
                                let prev = max(selectedTab - 1, 0)
                                withAnimation(.easeInOut(duration: 0.2)) { selectedTab = prev }
                            }
                        }
                )
            }
            .padding(.top, headerToPageTopPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .layoutPriority(1)
        }
        .overlay(alignment: .bottom) {
            if let message = toastMessage {
                HStack(spacing: 8) {
                    Image(systemName: storageWarningIcon)
                        .foregroundColor(.white)
                    Text(message)
                        .foregroundColor(.white)
                        .font(.caption2)
                        .bold()
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .background(toastColor)
                .clipShape(Capsule())
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isPlayerInteractionEnabled)
    }

    // Player content (below the persistent header)
    private var playerContentView: some View {
        VStack(spacing: 0) {
            VStack(spacing: deviceSizeCategory == .compact ? 4 : 6) {
                PlayerProgressSectionView(
                    watchViewModel: watchViewModel,
                    clock: watchViewModel.playbackClock,
                    title: displayTitle,
                    subtitle: displaySubtitle
                )

                PlayerControlsRowView(
                    watchViewModel: watchViewModel,
                    audioManager: watchViewModel.audioManager,
                    centerSize: controlCenterSize * 1.5,
                    sideSize: controlSkipSize * 1.5
                )
                .padding(.top, 2)

                PlayerSecondaryActionsRow(watchViewModel: watchViewModel) {
                    nativeVolumeControl
                }
                    .padding(.top, 0)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
            .disabled(watchViewModel.mode == .local && isLocalAudioLoading)
            .allowsHitTesting(isPlayerInteractionEnabled)
            .opacity(isPlayerInteractionEnabled ? 1.0 : 0.7)
            .simultaneousGesture(
                TapGesture().onEnded {
                    logPlayerUIState(reason: "playerContentTapDelivered")
                    watchViewModel.recordUserInteraction()

                }
            )

        }
        .overlay(alignment: .top) {
            LocalLoadingOverlayView(watchViewModel: watchViewModel, audioManager: watchViewModel.audioManager)
        }
        // Transient and outside layout: shown for a few seconds after an ad skip (PP-3).
        .overlay(alignment: .top) {
            AdSkippedOverlayView(audioManager: watchViewModel.audioManager)
        }
    }

    private var headerTitle: String {
        let baseTitle: String
        switch selectedTab {
        case 0: baseTitle = "Bookmarks"
        case 1: baseTitle = "Now Playing"
        case 2:
            if hasAudiobookNavigationPage {
                baseTitle = (watchViewModel.currentAudiobook?.chapters.isEmpty ?? true) ? "Segments" : "Chapters"
            } else {
                baseTitle = "Now Playing"
            }
        default: baseTitle = "Now Playing"
        }

        // Add sync indicator to title if current book is syncing
        return titleWithSyncIndicator(baseTitle: baseTitle)
    }
    
    private func titleWithSyncIndicator(baseTitle: String) -> String {
        guard let currentBook = watchViewModel.currentAudiobook,
              watchViewModel.syncingBookIds.contains(currentBook.id) else {
            return baseTitle
        }
        
        if let progress = watchViewModel.transferProgressByBook[currentBook.id] {
            if progress >= 1.0 {
                // Sync complete
                return baseTitle
            } else if progress > 0 {
                // Syncing with progress
                return "\(baseTitle)• \(Int(progress * 100))%"
            } else {
                // Queued/starting - use animated dots
                return "\(baseTitle)..."
            }
        } else {
            // Queued/starting - use animated dots
            return "\(baseTitle)..."
        }
    }


    private struct PlayerHeaderView: View {
        @Environment(\.appAccent) private var appAccent
        @ObservedObject var watchViewModel: WatchViewModel
        let title: String
        let isSyncing: Bool
        let syncProgress: Double?
        let onBack: () -> Void
        let onOpenSourceMenu: () -> Void
        let onOpenDiagnostics: () -> Void

        var body: some View {
            HStack(alignment: .center) {
                Button(action: {
                    Log.playerUI(
                        "playerHeaderBack action title=\(title) mode=\(watchViewModel.mode.rawValue) " +
                        "loading=\(watchViewModel.audioManager.isLoading) playing=\(watchViewModel.isPlaying)"
                    )
                    watchViewModel.recordUserInteraction()
                    onBack()
                }) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .medium))
                }
                .buttonStyle(.plain)
                .tint(.primary)
                .accessibilityLabel("Back")

                Spacer()

                HStack(spacing: 4) {
                    Text(title)
                        .font(.caption2)
                        .foregroundColor(titleColor)
                        .animation(.easeInOut(duration: 0.3), value: titleColor)
                    
                    // Mode indicator icon - tappable to switch modes
                    Button(action: {
                        Log.playerUI(
                            "playerHeaderMode action title=\(title) mode=\(watchViewModel.mode.rawValue) " +
                            "loading=\(watchViewModel.audioManager.isLoading) playing=\(watchViewModel.isPlaying)"
                        )
                        watchViewModel.recordUserInteraction()
                        toggleMode()
                    }) {
                        Image(systemName: modeIcon)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(modeIconColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(modeButtonAccessibilityLabel)
                    .accessibilityHint(modeToggleHint)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(title), \(modeAccessibilityLabel)")

                if isSyncing {
                    Button(action: {
                        Log.playerUI(
                            "playerHeaderDiagnostics action title=\(title) mode=\(watchViewModel.mode.rawValue) " +
                            "loading=\(watchViewModel.audioManager.isLoading) playing=\(watchViewModel.isPlaying)"
                        )
                        watchViewModel.recordUserInteraction()
                        onOpenDiagnostics()
                    }) {
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.system(size: 14, weight: .regular))
                            .foregroundColor(appAccent)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Sync in progress")
                    .accessibilityHint("Opens diagnostics")
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 0)
        }
        
        private var modeIcon: String {
            switch watchViewModel.mode {
            case .remote:
                return "iphone"
            case .local:
                return "applewatch"
            }
        }
        
        private var modeIconColor: Color {
            appAccent
        }
        
        private var modeAccessibilityLabel: String {
            switch watchViewModel.mode {
            case .remote:
                return "Remote mode active"
            case .local:
                return "Local mode active"
            }
        }

        private var modeButtonAccessibilityLabel: String {
            switch watchViewModel.mode {
            case .remote:
                return "Choose source"
            case .local:
                return "Switch to iPhone playback"
            }
        }
        
        private var modeToggleHint: String {
            switch watchViewModel.mode {
            case .remote:
                return "Open source menu to choose Watch or Phone"
            case .local:
                return "Switch to remote playback from iPhone"
            }
        }
        
        private var titleColor: Color {
            if title == "Now Playing" || title == "Bookmarks" || title.contains("Chapters") {
                return appAccent
            }
            return .secondary
        }
        
        private func toggleMode() {
            switch watchViewModel.mode {
            case .remote:
                #if DEBUG
                print("⏺ User opened source chooser via header")
                #endif
                onOpenSourceMenu()
                watchViewModel.infoMessage = "Choose Watch or Phone source"
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    if watchViewModel.infoMessage == "Choose Watch or Phone source" {
                        watchViewModel.infoMessage = nil
                    }
                }
            case .local:
                // Switch to remote mode
                #if DEBUG
                print("⏺ User toggled to remote mode via header")
                #endif
                if watchViewModel.audioManager.isPlaying {
                    watchViewModel.audioManager.pause()
                }
                watchViewModel.startWatchConnectivity()
                
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    if watchViewModel.isConnected {
                        watchViewModel.registerManualModeSelection(.remote)
                        watchViewModel.setMode(.remote)
                        watchViewModel.requestiPhoneStatus()
                    } else {
                        watchViewModel.infoMessage = "Open Audara on iPhone"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                            if watchViewModel.infoMessage == "Open Audara on iPhone" {
                                watchViewModel.infoMessage = nil
                            }
                        }
                    }
                }
            }
        }
    }

    private struct PlayerBannerView: View {
        @ObservedObject var watchViewModel: WatchViewModel
        let infoBannerColor: Color

        var body: some View {
            Group {
                if let msg = watchViewModel.storageWarning {
                    Text(msg)
                        .font(.caption2)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity)
                        .background(Color.red.opacity(0.85))
                        .cornerRadius(6)
                } else if let info = watchViewModel.infoMessage {
                    Text(info)
                        .font(.caption2)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity)
                        .background(infoBannerColor)
                        .cornerRadius(6)
                }
            }
        }
    }

    /// "Ad skipped · Undo" for a few seconds after an automatic skip. An overlay at the top edge:
    /// it takes no space in the layout and stays clear of the play/pause control. The whole pill
    /// is the Undo target. Observes the audio manager itself (the view model does not republish it).
    private struct AdSkippedOverlayView: View {
        @Environment(\.appAccent) private var appAccent
        @ObservedObject var audioManager: WatchAudioManager

        var body: some View {
            Group {
                if audioManager.adSkipEvent != nil {
                    Button {
                        audioManager.undoAdSkip()
                    } label: {
                        HStack(spacing: 6) {
                            Text("Ad skipped")
                                .foregroundColor(.white)
                            Text("Undo")
                                .fontWeight(.semibold)
                                .foregroundColor(appAccent)
                        }
                        .font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .background(Capsule().fill(Color.black.opacity(0.85)))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                    .transition(.opacity)
                    .accessibilityLabel("Ad skipped")
                    .accessibilityHint("Undo goes back to the start of the ad and plays it")
                }
            }
            .animation(.easeOut(duration: 0.2), value: audioManager.adSkipEvent?.id)
        }
    }

    /// Full-screen "Loading / Syncing / Preparing" cover for local playback. Observes the audio
    /// manager itself: `WatchViewModel` doesn't republish `isLoading` / `loadingProgress`, so
    /// reading them from `WatchContentView` left the overlay stale.
    private struct LocalLoadingOverlayView: View {
        @Environment(\.appAccent) private var appAccent
        @ObservedObject var watchViewModel: WatchViewModel
        @ObservedObject var audioManager: WatchAudioManager

        var body: some View {
            if watchViewModel.mode == .local && (audioManager.isLoading || (!audioManager.isPlaybackReady && watchViewModel.isCurrentBookSyncing)) {
                ZStack(alignment: .top) {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .ignoresSafeArea()
                    VStack(spacing: 8) {
                        if let syncProgress = watchViewModel.currentBookTransferProgress, watchViewModel.isCurrentBookSyncing {
                            ProgressView(value: syncProgress)
                                .progressViewStyle(.circular)
                                .tint(appAccent)
                            Text("Syncing from iPhone \(Int(syncProgress * 100))%")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        } else if audioManager.loadingProgress > 0 {
                            ProgressView(value: audioManager.loadingProgress)
                                .progressViewStyle(.circular)
                                .tint(appAccent)
                            Text("Loading \(Int(audioManager.loadingProgress * 100))%")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        } else {
                            ProgressView().tint(appAccent)
                            Text("Preparing…")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.top, 20)
                }
                .transition(.opacity)
            }
        }
    }

    /// Title, progress bar and chapter label. Observes the playback clock so that per-tick
    /// progress redraws only this block rather than all of `WatchContentView`.
    private struct PlayerProgressSectionView: View {
        let watchViewModel: WatchViewModel
        @ObservedObject var clock: WatchPlaybackClock
        let title: String
        let subtitle: String?

        var body: some View {
            PlayerProgressBarView(
                title: title,
                subtitle: subtitle,
                chapterIndexLabel: chapterIndexLabel,
                progress: clock.progress,
                totalDuration: watchViewModel.duration,
                isPreparing: false,
                syncProgress: nil,
                showSyncIndicator: false,
                chapters: watchViewModel.currentAudiobook?.chapters
            )
        }

        private var elapsedTime: Double {
            if watchViewModel.mode == .local { return watchViewModel.audioManager.currentTime }
            return max(0, min(1, clock.progress)) * max(1, watchViewModel.duration)
        }

        private var chapterIndexLabel: String {
            if let chapters = watchViewModel.currentAudiobook?.chapters, !chapters.isEmpty {
                let currentTime = elapsedTime
                let sortedChapters = chapters.sorted { $0.startTime < $1.startTime }
                var chapterIndex = 0
                for (index, chapter) in sortedChapters.enumerated() {
                    if currentTime >= chapter.startTime {
                        chapterIndex = index
                    } else {
                        break
                    }
                }
                return String(format: "%03d", chapterIndex + 1)
            }
            if let segs = watchViewModel.currentAudiobook?.segments, !segs.isEmpty {
                return String(format: "%03d", segmentIndex(for: segs) + 1)
            }
            return ""
        }

        private func segmentIndex(for segments: [WatchAudioSegment]) -> Int {
            let sortedSegments: [WatchAudioSegment]
            let hasStartTimes = segments.contains { $0.startTime > 0 }
            if hasStartTimes {
                sortedSegments = segments.sorted { $0.startTime < $1.startTime }
            } else {
                sortedSegments = segments.sorted { $0.segmentIndex < $1.segmentIndex }
            }

            let duration = max(1.0, watchViewModel.duration)
            let currentTime: Double = {
                if watchViewModel.mode == .local {
                    return watchViewModel.audioManager.currentTime
                }
                return max(0, min(1, clock.progress)) * duration
            }()

            // Try to determine the segment based on timing metadata first.
            if hasStartTimes {
                for (idx, segment) in sortedSegments.enumerated() {
                    let start = max(0, segment.startTime)
                    let end: Double = {
                        if idx + 1 < sortedSegments.count {
                            return max(start, sortedSegments[idx + 1].startTime)
                        }
                        if segment.duration > 0 {
                            return start + segment.duration
                        }
                        return duration
                    }()

                    if currentTime >= start && currentTime < end {
                        return idx
                    }
                }
            }

            // Fallbacks when timing metadata is missing or current time is out of bounds.
            if watchViewModel.mode == .local {
                return max(0, min(watchViewModel.audioManager.currentSegmentIndex, sortedSegments.count - 1))
            }

            let progressBasedIndex = Int(round(max(0, min(1, clock.progress)) * Double(max(sortedSegments.count - 1, 0))))
            return max(0, min(progressBasedIndex, sortedSegments.count - 1))
        }
    }

    private struct PlayerSyncIndicatorView: View {
        @Environment(\.appAccent) private var appAccent
        @ObservedObject var watchViewModel: WatchViewModel
        @ObservedObject var audioManager: WatchAudioManager

        var body: some View {
            Group {
                if watchViewModel.isSyncing || audioManager.isLoading {
                    VStack(spacing: 4) {
                        if audioManager.isLoading {
                            HStack(spacing: 6) {
                                if audioManager.loadingProgress > 0 {
                                    ProgressView(value: audioManager.loadingProgress)
                                        .scaleEffect(0.5)
                                        .tint(appAccent)
                                    Text("\(Int(audioManager.loadingProgress * 100))%")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                } else {
                                    ProgressView().scaleEffect(0.7).tint(appAccent)
                                    Text("Preparing…")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }
                        } else {
                            transferProgressView
                        }
                    }
                }
            }
        }

        private var transferProgressView: some View {
            VStack(spacing: 3) {
                if let progress = watchViewModel.currentBookTransferProgress,
                    watchViewModel.isCurrentBookSyncing {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .scaleEffect(0.8)
                        .tint(appAccent)
                } else if !watchViewModel.transferProgressByBook.isEmpty {
                    let totalProgress = watchViewModel.transferProgressByBook.values.reduce(0, +) / Double(watchViewModel.transferProgressByBook.count)
                    ProgressView(value: totalProgress)
                        .progressViewStyle(.linear)
                        .scaleEffect(0.8)
                        .tint(appAccent)
                } else {
                    ProgressView()
                        .scaleEffect(0.6)
                        .tint(appAccent)
                }
            }
        }
    }

    private struct PlayerControlsRowView: View {
        @ObservedObject var watchViewModel: WatchViewModel
        /// Observed directly: the view model does not republish `isStartingPlayback`.
        @ObservedObject var audioManager: WatchAudioManager
        let centerSize: CGFloat
        let sideSize: CGFloat

        var body: some View {
            GeometryReader { geo in
                let width = geo.size.width
                let spacing = controlsSpacing(for: width)
                let tapPadding = controlPadding(for: width)
                let budget = width - (spacing * 2) - (tapPadding * 2 * 3)
                let desired = (sideSize * 2) + max(centerSize, sideSize + 2)
                let scale = max(0.7, min(1.0, budget / max(1, desired)))
                let effSide = sideSize * scale
                let effCenter = max(centerSize, sideSize + 2) * scale

                HStack(alignment: .center, spacing: spacing) {
                    PlainIconButton(systemName: skipSymbol(forward: false), size: effSide, tapPadding: tapPadding) {
                        Log.playerUI(
                            "playerControl action=skipBackward mode=\(watchViewModel.mode.rawValue) " +
                            "loading=\(watchViewModel.audioManager.isLoading) playing=\(watchViewModel.isPlaying)"
                        )
                        watchViewModel.skipBackward()
                    }
                    // While local playback is starting (headphones connecting, route picker, buffering) a
                    // spinner replaces the Play icon. The button stays tappable: a tap asks the player
                    // to start again, and the audio manager's start timeout always clears the state.
                    PlainIconButton(
                        systemName: watchViewModel.isPlaying ? "pause.fill" : "play.fill",
                        size: effCenter,
                        tapPadding: tapPadding,
                        isBusy: isStartingLocalPlayback,
                        busyLabel: "Connecting"
                    ) {
                        Log.playerUI(
                            "playerControl action=playPause mode=\(watchViewModel.mode.rawValue) " +
                            "loading=\(watchViewModel.audioManager.isLoading) playingBefore=\(watchViewModel.isPlaying) " +
                            "starting=\(audioManager.isStartingPlayback)"
                        )
                        watchViewModel.playPause()
                    }
                    PlainIconButton(systemName: skipSymbol(forward: true), size: effSide, tapPadding: tapPadding) {
                        Log.playerUI(
                            "playerControl action=skipForward mode=\(watchViewModel.mode.rawValue) " +
                            "loading=\(watchViewModel.audioManager.isLoading) playing=\(watchViewModel.isPlaying)"
                        )
                        watchViewModel.skipForward()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .frame(height: 44)
            .padding(.vertical, 2)
        }

        private var isStartingLocalPlayback: Bool {
            // `isPlaying` can already read true while the player is still waiting (rate is set at once),
            // so the spinner is driven by the start state alone.
            watchViewModel.mode == .local && audioManager.isStartingPlayback
        }

        private func controlsSpacing(for w: CGFloat) -> CGFloat {
            if w <= 162 { return 8 }
            if w <= 184 { return 10 }
            return 12
        }

        private func controlPadding(for w: CGFloat) -> CGFloat {
            if w <= 162 { return 6 }
            if w <= 184 { return 7 }
            return 8
        }

        private func skipSymbol(forward: Bool) -> String {
            let seconds = forward ? watchViewModel.skipForwardInterval : watchViewModel.skipBackwardInterval
            let rounded = max(1, Int(seconds.rounded()))
            let supported: Set<Int> = [5, 10, 15, 30, 45, 60]
            if supported.contains(rounded) {
                return "\(forward ? "goforward" : "gobackward").\(rounded)"
            }
            return forward ? "goforward" : "gobackward"
        }
    }

    private struct PlayerSecondaryActionsRow<VolumeView: View>: View {
        @Environment(\.appAccent) private var appAccent
        @ObservedObject var watchViewModel: WatchViewModel
        let volumeControl: VolumeView
        @State private var showSleepSheet = false
        @State private var showSpeedSheet = false

        init(watchViewModel: WatchViewModel, @ViewBuilder volumeControl: () -> VolumeView) {
            self.watchViewModel = watchViewModel
            self.volumeControl = volumeControl()
        }

        var body: some View {
            HStack {
                // Sleep timer button
                Button(action: {
                    Log.playerUI(
                        "playerSecondary action=sleepTimer mode=\(watchViewModel.mode.rawValue) " +
                        "loading=\(watchViewModel.audioManager.isLoading) playing=\(watchViewModel.isPlaying)"
                    )
                    watchViewModel.recordUserInteraction()
                    showSleepSheet = true
                }) {
                    Image(systemName: watchViewModel.sleepTimerActive ? "moon.fill" : "moon")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundColor(watchViewModel.sleepTimerActive ? .orange : .secondary)
                        .frame(minWidth: 32, minHeight: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(watchViewModel.sleepTimerActive ? "Sleep timer active" : "Sleep timer")
                .sheet(isPresented: $showSleepSheet) {
                    SleepTimerSheet(watchViewModel: watchViewModel)
                }

                Spacer()

                volumeControl
                    .frame(width: 28, height: 20)
                    .clipped()

                Spacer()

                // Playback speed button
                Button(action: {
                    Log.playerUI(
                        "playerSecondary action=speed mode=\(watchViewModel.mode.rawValue) " +
                        "loading=\(watchViewModel.audioManager.isLoading) playing=\(watchViewModel.isPlaying)"
                    )
                    watchViewModel.recordUserInteraction()
                    showSpeedSheet = true
                }) {
                    Text(speedLabel)
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(minWidth: 32, minHeight: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Playback speed: \(speedLabel)")
                .sheet(isPresented: $showSpeedSheet) {
                    SpeedPickerSheet(watchViewModel: watchViewModel)
                }
            }
            .padding(.horizontal, 8)
        }

        private var speedLabel: String {
            let r = watchViewModel.playbackRate
            if r == Float(Int(r)) { return "\(Int(r))×" }
            return String(format: "%.2g×", r)
        }
    }

    private struct SleepTimerSheet: View {
        @ObservedObject var watchViewModel: WatchViewModel
        @Environment(\.dismiss) private var dismiss
        private let options: [(label: String, minutes: Int)] = [
            ("5 min", 5), ("10 min", 10), ("15 min", 15),
            ("30 min", 30), ("45 min", 45), ("60 min", 60)
        ]
        var body: some View {
            ScrollView {
                VStack(spacing: 6) {
                    if watchViewModel.sleepTimerActive {
                        Button(action: {
                            watchViewModel.stopSleepTimer()
                            dismiss()
                        }) {
                            Label("Cancel Timer", systemImage: "xmark.circle")
                                .font(.caption)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                    ForEach(options, id: \.minutes) { opt in
                        Button(action: {
                            watchViewModel.startSleepTimer(minutes: opt.minutes)
                            dismiss()
                        }) {
                            Text(opt.label)
                                .font(.caption)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(8)
            }
            .navigationTitle("Sleep Timer")
        }
    }

    private struct SpeedPickerSheet: View {
        @Environment(\.appAccent) private var appAccent
        @ObservedObject var watchViewModel: WatchViewModel
        @Environment(\.dismiss) private var dismiss
        private let speeds: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
        var body: some View {
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(speeds, id: \.self) { speed in
                        Button(action: {
                            watchViewModel.setPlaybackRate(speed)
                            dismiss()
                        }) {
                            HStack {
                                Text(speedLabel(speed))
                                    .font(.caption)
                                Spacer()
                                if abs(watchViewModel.playbackRate - speed) < 0.01 {
                                    Image(systemName: "checkmark")
                                        .font(.caption2)
                                        .foregroundColor(appAccent)
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(8)
            }
            .navigationTitle("Speed")
        }
        private func speedLabel(_ s: Float) -> String {
            if s == Float(Int(s)) { return "\(Int(s))×" }
            return String(format: "%.2g×", s)
        }
    }

    private struct PlayerTimeView: View {
        @ObservedObject var watchViewModel: WatchViewModel
        @ObservedObject var clock: WatchPlaybackClock

        var body: some View {
            let elapsed: Double = {
                if watchViewModel.mode == .local { return watchViewModel.audioManager.currentTime }
                return max(0, min(1, clock.progress)) * max(1, watchViewModel.duration)
            }()

            HStack {
                Text(clock.formattedTime)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundColor(.secondary)
                    .accessibilityLabel("Elapsed time")
                Spacer()
                Text("\(formatTime(max(0, watchViewModel.duration - elapsed)))")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundColor(.secondary)
                    .accessibilityLabel("Time remaining")
            }
            .padding(.horizontal, 8)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Playback time")
            .accessibilityValue("Elapsed: \(clock.formattedTime), Remaining: \(formatTime(max(0, watchViewModel.duration - elapsed)))")
        }

        private func formatTime(_ time: Double) -> String {
            let total = Int(time)
            let hours = total / 3600
            let minutes = (total / 60) % 60
            let seconds = total % 60
            if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
            return String(format: "%d:%02d", minutes, seconds)
        }
    }

    private struct PlayerProgressBarView: View {
        let title: String
        let subtitle: String?
        let chapterIndexLabel: String
        let progress: Double
        let totalDuration: Double
        let isPreparing: Bool
        let syncProgress: Double?
        let showSyncIndicator: Bool
        let chapters: [WatchChapter]? // Add chapters parameter

        var body: some View {
            VStack(spacing: 4) {
                ScrollingTitleText(title: title)
                    .padding(.bottom, titleBottomPadding)

                // Chapter-aware progress bar
                ChapterAwareProgressBar(
                    progress: max(0, min(1, progress)),
                    chapters: chapters ?? [],
                    totalDuration: totalDuration,
                    height: progressBarHeight
                )

                // Podcast name (left) and time remaining (right) below progress bar
                HStack(alignment: .firstTextBaseline) {
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .allowsTightening(true)
                            .truncationMode(.tail)
                            .foregroundColor(.secondary)
                    } else if shouldShowIndexLabel {
                        Text(chapterIndexLabel)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer(minLength: 4)
                    Text(remainingTimeText)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                        .accessibilityLabel("Time remaining")
                }
                .padding(.top, 1)
            }
            .padding(.horizontal, 2)
        }

        private var titleBottomPadding: CGFloat {
            let h = WKInterfaceDevice.current().screenBounds.height
            if h <= 170 { return 2 }
            if h <= 200 { return 3 }
            return 4
        }

        private var elapsedTime: Double {
            let clamped = max(0, min(1, progress))
            let duration = max(0, totalDuration)
            return clamped * duration
        }

        private var remainingTimeText: String {
            let remaining = max(0, totalDuration - elapsedTime)
            return "\(remaining.formattedHMS())"
        }

        private var progressBarHeight: CGFloat {
            let h = WKInterfaceDevice.current().screenBounds.height
            if h <= 170 { return 4 }
            if h <= 200 { return 5 }
            return 6
        }

        private var shouldShowIndexLabel: Bool {
            let h = WKInterfaceDevice.current().screenBounds.height
            return h > 170
        }
    }

    private struct ScrollingTitleText: View {
        let title: String

        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @ScaledMetric(relativeTo: .caption) private var titleHeight: CGFloat = 17
        @State private var textWidth: CGFloat = 0
        @State private var containerWidth: CGFloat = 0
        @State private var isAnimating = false

        private let copySpacing: CGFloat = 26
        private let scrollPointsPerSecond: CGFloat = 24

        var body: some View {
            GeometryReader { proxy in
                HStack(spacing: shouldScroll ? copySpacing : 0) {
                    titleText
                        .background(widthReader)

                    if shouldScroll {
                        titleText
                    }
                }
                .offset(x: isAnimating && shouldScroll ? -(textWidth + copySpacing) : 0)
                .frame(width: proxy.size.width, alignment: shouldScroll ? .leading : .center)
                .mask {
                    if shouldScroll {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: .black, location: 0.08),
                                .init(color: .black, location: 0.92),
                                .init(color: .clear, location: 1.0)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    } else {
                        Color.black
                    }
                }
                .onAppear {
                    containerWidth = proxy.size.width
                    restartAnimation()
                }
                .onChange(of: proxy.size.width) { _oldWidth, newWidth in
                    containerWidth = newWidth
                    restartAnimation()
                }
            }
            .frame(height: titleHeight)
            .clipped()
            .onPreferenceChange(ScrollingTitleWidthPreferenceKey.self) { newWidth in
                textWidth = newWidth
                restartAnimation()
            }
            .onChange(of: title) { _oldTitle, _newTitle in
                restartAnimation()
            }
            .onChange(of: reduceMotion) { _oldValue, _newValue in
                restartAnimation()
            }
            .accessibilityLabel(title)
        }

        private var titleText: some View {
            Text(title)
                .font(.caption)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }

        private var widthReader: some View {
            GeometryReader { proxy in
                Color.clear.preference(key: ScrollingTitleWidthPreferenceKey.self, value: proxy.size.width)
            }
        }

        private var shouldScroll: Bool {
            !reduceMotion && textWidth > containerWidth + 1
        }

        private var scrollDuration: Double {
            let distance = max(textWidth + copySpacing, 1)
            return max(8, Double(distance / scrollPointsPerSecond))
        }

        private func restartAnimation() {
            isAnimating = false
            guard shouldScroll else { return }

            DispatchQueue.main.async {
                withAnimation(.linear(duration: scrollDuration).delay(1.1).repeatForever(autoreverses: false)) {
                    isAnimating = true
                }
            }
        }
    }

    private struct ScrollingTitleWidthPreferenceKey: PreferenceKey {
        static var defaultValue: CGFloat = 0

        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            value = max(value, nextValue())
        }
    }

    // MARK: - Helpers
    private var transferProgressView: some View {
        VStack(spacing: 3) {
            if let progress = watchViewModel.currentBookTransferProgress,
               watchViewModel.isCurrentBookSyncing {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .scaleEffect(0.8)
                    .tint(appAccent)
            } else if !watchViewModel.transferProgressByBook.isEmpty {
                let totalProgress = watchViewModel.transferProgressByBook.values.reduce(0, +) / Double(watchViewModel.transferProgressByBook.count)
                ProgressView(value: totalProgress)
                    .progressViewStyle(.linear)
                    .scaleEffect(0.8)
                    .tint(appAccent)
            } else {
                ProgressView()
                    .scaleEffect(0.6)
                    .tint(appAccent)
            }
        }
    }
    
    private var infoBannerColor: Color {
        guard let info = watchViewModel.infoMessage else {
            return appAccent.opacity(0.85)
        }
        if info.lowercased().contains("failed") || info.lowercased().contains("error") {
            return Color.red.opacity(0.9)
        } else if info.lowercased().contains("ready") || info.lowercased().contains("complete") {
            return Color.green.opacity(0.8)
        } else {
            return appAccent.opacity(0.85)
        }
    }

    // Toast helpers
    private var toastMessage: String? {
        if let warn = watchViewModel.storageWarning { return warn }
        if let info = watchViewModel.infoMessage {
            return info
        }
        return nil
    }
    private var toastColor: Color {
        if watchViewModel.storageWarning != nil { return Color.red.opacity(0.9) }
        return infoBannerColor
    }
    private var storageWarningIcon: String {
        return watchViewModel.storageWarning != nil ? "exclamationmark.triangle.fill" : "info.circle.fill"
    }

    private var computedSyncProgress: Double? {
        if let progress = watchViewModel.currentBookTransferProgress, watchViewModel.isCurrentBookSyncing {
            return progress
        } else if !watchViewModel.transferProgressByBook.isEmpty {
            let total = watchViewModel.transferProgressByBook.values.reduce(0, +)
            return total / Double(watchViewModel.transferProgressByBook.count)
        }
        return nil
    }

    private var tightVerticalSpacing: CGFloat {
        let h = WKInterfaceDevice.current().screenBounds.height
        return h <= 170 ? 5 : 6
    }

    private func pageOffset(for tab: Int, width: CGFloat) -> CGFloat {
        CGFloat(tab - selectedTab) * width
    }

    private var headerToPageTopPadding: CGFloat {
        let h = WKInterfaceDevice.current().screenBounds.height
        let base: CGFloat = h <= 170 ? 6 : (h <= 200 ? 8 : 10)
        // The orange "Play on Watch" capsule adds a row above the page; tighten the gap so the
        // bottom control row stays on screen on 46mm / Ultra.
        let capsuleShowing = watchViewModel.localFilesAvailableOffline && watchViewModel.mode == .remote
        return capsuleShowing ? max(base - 6, 2) : base
    }

    private var inlineSyncStatusMessage: String? {
        let hasRemoteContext: Bool = {
            guard watchViewModel.mode == .remote else { return false }
            let contentType = watchViewModel.remoteContentType?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            let hasTypedRemoteContent = !contentType.isEmpty && contentType != "none"
            let hasRemoteTitle = !(watchViewModel.remoteContentTitle?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty ?? true)
            return hasTypedRemoteContent || hasRemoteTitle || watchViewModel.isPlaying
        }()

        if watchViewModel.currentAudiobook != nil || watchViewModel.currentEpisode != nil || hasRemoteContext {
            return nil
        }
        if watchViewModel.isSyncing {
            if let info = watchViewModel.infoMessage, !info.isEmpty { return info }
            return "Sync in progress…"
        }
        return "Choose Watch or Phone source to start playback."
    }

    private var hasActiveLocalPlayback: Bool {
        watchViewModel.mode == .local && watchViewModel.audioManager.isPlaying
    }

    private var hasActiveRemotePlayback: Bool {
        watchViewModel.mode == .remote && watchViewModel.isPlaying
    }

    private var nowPlayingIcon: String {
        watchViewModel.presentationState.isPlaying ? "play.circle.fill" : "pause.circle.fill"
    }

    private var isPlayerInteractionEnabled: Bool {
        scenePhase == .active && !isLuminanceReduced
    }

    private var nativeVolumeControl: some View {
        VolumeControl(
            isLocalPlayback: watchViewModel.mode == .local,
            shouldOwnCrown: shouldVolumeControlOwnCrown,
            focusRequest: volumeFocusRequest
        )
        .id("\(watchViewModel.mode.rawValue)-\(volumeFocusRequest)")
    }

    private var shouldVolumeControlOwnCrown: Bool {
        router.isShowingPlayer &&
        selectedTab == 1 &&
        isPlayerInteractionEnabled &&
        !isLocalAudioLoading
    }

    private func requestVolumeControlFocus(reason: String) {
        guard shouldVolumeControlOwnCrown else { return }
        volumeFocusRequest &+= 1
        Log.playerUI("volumeFocusRequest reason=\(reason) token=\(volumeFocusRequest)")
    }

    private var playerUIStateSummary: String {
        "scenePhase=\(String(describing: scenePhase)) " +
        "luminanceReduced=\(isLuminanceReduced) " +
        "interactionEnabled=\(isPlayerInteractionEnabled) " +
        "route=\(String(describing: router.path.last)) " +
        "pathDepth=\(router.path.count) " +
        "selectedTab=\(selectedTab) " +
        "playerTabVisible=\(isPlayerTabVisible) " +
        "mode=\(watchViewModel.mode.rawValue) " +
        "isPlaying=\(watchViewModel.isPlaying) " +
        "localPlaying=\(watchViewModel.audioManager.isPlaying) " +
        "loading=\(watchViewModel.audioManager.isLoading) " +
        "duration=\(String(format: "%.1f", watchViewModel.duration)) " +
        "progress=\(String(format: "%.3f", watchViewModel.playbackClock.progress))"
    }

    private func logPlayerUIState(reason: String) {
        Log.playerUI("playerUIState reason=\(reason) \(playerUIStateSummary)")
    }

    // Crown focus is managed by WKInterfaceVolumeControl — no custom focus sync needed

    private func logDisplayState(reason: String) {
        let pathDepth = router.path.count
        Log.info(
            "💡 Display state (\(reason)): " +
            "scenePhase=\(String(describing: scenePhase)), " +
            "isLuminanceReduced=\(isLuminanceReduced), " +
            "selectedTab=\(selectedTab), " +
            "playerRouteVisible=\(router.isShowingPlayer), " +
            "playerTabVisible=\(isPlayerTabVisible), " +
            "pathDepth=\(pathDepth)"
        )
    }

    private var hasAudiobookNavigationPage: Bool {
        watchViewModel.currentAudiobook != nil
    }

    private func normalizeSelectedTabIfNeeded() {
        guard !hasAudiobookNavigationPage, selectedTab == 2 else { return }
        selectedTab = 1
    }

    private var isAudioPlaying: Bool {
        watchViewModel.isPlaying || watchViewModel.audioManager.isPlaying
    }

    // MARK: - Heartbeat Logger

    private func startHeartbeatTimer() {
        guard heartbeatTimer == nil else { return }
        // The heartbeat exists solely to log display state. When diagnostic capture
        // is off (the release default) the log call is a no-op, so the 30s timer
        // would be pure wasted CPU wakeups — skip it entirely.
        guard DiagnosticLogStore.shared.isCaptureEnabled else { return }
        Log.info("⌚ [HEARTBEAT] Starting 30s display state heartbeat")
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { _ in
            Task { @MainActor in
                self.logDisplayState(reason: "heartbeat")
            }
        }
    }

    private func stopHeartbeatTimer() {
        guard heartbeatTimer != nil else { return }
        Log.info("⌚ [HEARTBEAT] Stopping display state heartbeat")
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    // MARK: - Idle Return to Player

    private static let idleReturnThreshold: TimeInterval = 15

    /// Schedules the idle-return deadline if audio is playing and the user is off the player
    /// screen. Any activity — transport controls *or* navigation — reschedules it, so browsing
    /// the library while audio plays never yanks the user back to the player.
    ///
    /// Event-driven rather than polled: exact timing is not required, so a single cancellable
    /// work item replaces the former 5s repeating timer (~12 wakeups/min during playback).
    /// Safe to call repeatedly — each call supersedes any pending deadline.
    private func scheduleIdleReturnIfNeeded() {
        cancelIdleReturn()
        guard isAudioPlaying else { return }
        // Already on player — nothing to return to.
        guard router.path.last != .player else { return }

        let work = DispatchWorkItem { [self] in
            idleReturnWork = nil
            checkIdleReturnCondition()
        }
        idleReturnWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleReturnThreshold, execute: work)
    }

    private func cancelIdleReturn() {
        guard let work = idleReturnWork else { return }
        work.cancel()
        idleReturnWork = nil
    }

    /// Records user activity and pushes the idle-return deadline back.
    private func noteActivityForIdleReturn() {
        watchViewModel.recordUserInteraction()
        scheduleIdleReturnIfNeeded()
    }

    private func checkIdleReturnCondition() {
        guard isAudioPlaying else { return }
        // Already on player — nothing to return to
        if router.path.last == .player { return }

        let idleSecs = Date().timeIntervalSince(watchViewModel.lastUserInteractionTime)
        // The deadline may have been scheduled before a later interaction that did not
        // reschedule it; re-check against the authoritative timestamp before acting.
        guard idleSecs >= Self.idleReturnThreshold else {
            Log.info("⌚ [RETURN] Deadline fired but idle only \(Int(idleSecs))s — rescheduling")
            scheduleIdleReturnIfNeeded()
            return
        }
        Log.info("⌚ [RETURN] Idle \(Int(idleSecs))s ≥ \(Int(Self.idleReturnThreshold))s — returning to player")
        returnToPlayer()
    }

    private func returnToPlayer() {
        router.replacePath(with: [.player])
        selectedTab = 1
    }

    private func handleAppBecameActive() {
        // Ask the iPhone what is playing straight away (deduplicated with the
        // reachability-triggered request). Reachability windows are short, so a
        // deferred request is often lost when the screen dims.
        if watchViewModel.mode == .remote || watchViewModel.isConnected {
            watchViewModel.requestiPhoneStatusWithValidation(force: false, origin: .manual)
        }

        if router.path.isEmpty && (hasActiveLocalPlayback || hasActiveRemotePlayback) {
            router.showPlayer()
            selectedTab = 1
            return
        }

        if router.path.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [self] in
                guard router.path.isEmpty else { return }
                if hasActiveLocalPlayback || hasActiveRemotePlayback {
                    router.showPlayer()
                    selectedTab = 1
                }
            }
        }
    }

    @ViewBuilder
    private func destinationView(for route: WatchRoute) -> some View {
        switch route {
        case .watchMenu:
            WatchSourceSubmenuView()
                .environmentObject(watchViewModel)
                .environmentObject(router)
        case .continueListening:
            WatchContinueListeningView(
                viewModel: watchViewModel,
                source: .watchLocal,
                onSelected: {
                    watchViewModel.registerManualModeSelection(.local)
                    router.showPlayer()
                    selectedTab = 1
                }
            )
        case .localOnDeck:
            WatchPhoneOnDeckView(
                source: .watchLocal,
                onSelected: {
                    watchViewModel.registerManualModeSelection(.local)
                    router.showPlayer()
                    selectedTab = 1
                }
            )
            .environmentObject(watchViewModel)
            .environmentObject(router)
        case .watchAudiobooks:
            WatchAudiobooksView(
                viewModel: watchViewModel,
                onSelected: {
                    watchViewModel.registerManualModeSelection(.local)
                    router.showPlayer()
                    selectedTab = 1
                }
            )
        case .manageDownloads:
            WatchManageDownloadsView()
                .environmentObject(watchViewModel)
        case .iPhoneLibrary:
            WatchRemoteLibraryView()
                .environmentObject(watchViewModel)
        case .phoneMenu:
            PhoneSourceSubmenuView()
                .environmentObject(watchViewModel)
        case .phoneContinueListening:
            WatchContinueListeningView(
                viewModel: watchViewModel,
                source: .phoneRemote,
                onSelected: {
                    router.showPlayer()
                    selectedTab = 1
                }
            )
        case .phoneOnDeck:
            WatchPhoneOnDeckView()
                .environmentObject(watchViewModel)
                .environmentObject(router)
        case .phonePlaylists:
            WatchPhonePlaylistsView()
                .environmentObject(watchViewModel)
                .environmentObject(router)
        case .phonePlaylistDetail(let id):
            WatchPhonePlaylistDetailView(playlistId: id)
                .environmentObject(watchViewModel)
                .environmentObject(router)
        case .localPlaylists:
            WatchLocalPlaylistsView()
                .environmentObject(watchViewModel)
                .environmentObject(router)
        case .localPlaylistDetail(let id):
            WatchLocalPlaylistDetailView(playlistId: id)
                .environmentObject(watchViewModel)
                .environmentObject(router)
        case .syncQueue:
            WatchSyncQueueView()
                .environmentObject(watchViewModel)
        case .diagnostics:
            if WatchFeatureFlags.diagnosticsEnabled {
                WatchSyncDiagnosticsView()
                    .environmentObject(watchViewModel)
            } else {
                List {
                    Section {
                        Text("Diagnostics are not available in this build.")
                            .foregroundColor(.secondary)
                    }
                }
                .navigationTitle("Diagnostics")
            }
        case .player:
            playerView
                .navigationBarBackButtonHidden(true)
                .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var sourceChooserSheet: some View {
        NavigationStack {
            List {
                Button(action: {
                    showSourceChooser = false
                    choosePhoneSource()
                }) {
                    Label("iPhone", systemImage: "iphone")
                }

                Button(action: {
                    showSourceChooser = false
                    chooseWatchSource()
                }) {
                    Label("On This Watch", systemImage: "applewatch")
                }

                if WatchFeatureFlags.diagnosticsEnabled {
                    Button(action: {
                        showSourceChooser = false
                        router.showDiagnostics()
                    }) {
                        Label("Diagnostics", systemImage: "stethoscope")
                    }
                }
            }
            .navigationTitle("Listen On")
        }
    }

    private func choosePhoneSource() {
        #if DEBUG
        print("⏺ User selected Phone mode")
        #endif
        watchViewModel.startWatchConnectivity()

        if watchViewModel.mode == .local && watchViewModel.audioManager.isPlaying {
            watchViewModel.audioManager.pause()
        }
        watchViewModel.registerManualModeSelection(.remote)
        watchViewModel.setMode(.remote)

        if watchViewModel.isConnected {
            watchViewModel.requestiPhoneStatus()
        }

        // Always show the player — if we have a restored audiobook from a
        // previous session the user can see what was playing and tap play
        // (the command will queue via transferUserInfo if iPhone is unreachable).
        router.showPlayer()
        selectedTab = 1
    }

    private func chooseWatchSource() {
        watchViewModel.registerManualModeSelection(.local)
        router.showLocalLibrary()
    }
}

struct WatchContentView_Previews: PreviewProvider {
    static var previews: some View {
        WatchContentView()
    }
}

#if DEBUG
// MARK: - UI test fixture (test-only)
extension WatchContentView {
    /// Test-only: with `-uiTestPlayerFixture` the app opens straight onto a synthetic remote audiobook
    /// player so `WatchPlayerFitUITests` can measure the real screen. Not compiled into release builds.
    fileprivate func applyUITestPlayerFixtureIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-uiTestPlayerFixture") else { return }
        let env = ProcessInfo.processInfo.environment
        let title = env["UITEST_PLAYER_TITLE"] ?? "The Extraordinary Adventures of a Traveller Beyond the Stars"
        let showBanner = env["UITEST_PLAYER_BANNER"] == "1"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            watchViewModel.mode = .remote
            watchViewModel.remoteContentTitle = title
            watchViewModel.remoteContentType = "audiobook"
            watchViewModel.duration = 18_000
            watchViewModel.playbackClock.update(progress: 0.3, formattedTime: "1:30:00")
            watchViewModel.currentAudiobook = WatchAudiobook(from: [
                "title": title,
                "author": "Alexandra Montgomery",
                "duration": 18_000.0,
                "chapters": [
                    ["title": "A beginning", "startTime": 0.0, "duration": 9_000.0],
                    ["title": "A journey", "startTime": 9_000.0, "duration": 9_000.0]
                ]
            ])
            watchViewModel.localFilesAvailableOffline = showBanner
            router.showPlayer()
            selectedTab = 1
        }
    }
}
#endif

// MARK: - Menu
extension WatchContentView {
    private var displayTitle: String {
        if watchViewModel.mode == .remote,
           let remoteTitle = watchViewModel.remoteContentTitle,
           !remoteTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return remoteTitle
        }

        if let audiobookTitle = watchViewModel.currentAudiobook?.title {
            if let r = audiobookTitle.range(of: "\\s-\\sSegment\\s\\d+$", options: [.regularExpression]) {
                return String(audiobookTitle[..<r.lowerBound])
            }
            return audiobookTitle
        }

        if watchViewModel.mode != .remote,
           let episodeTitle = watchViewModel.currentEpisode?.title,
           !episodeTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return episodeTitle
        }

        let raw = "Nothing Playing"
        if let r = raw.range(of: "\\s-\\sSegment\\s\\d+$", options: [.regularExpression]) {
            return String(raw[..<r.lowerBound])
        }
        return raw
    }

    private var displaySubtitle: String? {
        if watchViewModel.mode != .remote,
           let podcastTitle = watchViewModel.currentEpisode?.podcastTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !podcastTitle.isEmpty {
            return podcastTitle
        }

        if watchViewModel.mode == .remote,
           let contentType = watchViewModel.remoteContentType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           (contentType.contains("podcast") || contentType.contains("episode")),
           let remoteSubtitle = watchViewModel.remoteContentSubtitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !remoteSubtitle.isEmpty {
            return remoteSubtitle
        }

        return nil
    }
    private var sourceHomeView: some View {
        List {
            if watchViewModel.presentationState.isEligible {
                Button(action: { router.showPlayer() }) {
                    Label("Now Playing", systemImage: nowPlayingIcon)
                }
            }

            NavigationLink(value: WatchRoute.phoneMenu) {
                Label("iPhone", systemImage: "iphone")
            }

            Button(action: chooseWatchSource) {
                Label("On This Watch", systemImage: "applewatch")
            }

            if WatchFeatureFlags.diagnosticsEnabled {
                NavigationLink(value: WatchRoute.diagnostics) {
                    Text("Diagnostics")
                }
            }
        }
        .navigationTitle("Audara")
    }
}

private struct WatchSourceSubmenuView: View {
    @EnvironmentObject var watchViewModel: WatchViewModel
    @EnvironmentObject var router: WatchRouter

    private var hasLocalContentLoaded: Bool {
        if let book = watchViewModel.currentAudiobook {
            return watchViewModel.audioManager.hasLocalAudioFile(for: book.id)
        }
        return false
    }

    var body: some View {
        List {
            if watchViewModel.presentationState.isLocalEligible {
                Button(action: { router.showPlayer() }) {
                    Label("Now Playing", systemImage: watchViewModel.presentationState.isPlaying ? "play.circle.fill" : "pause.circle.fill")
                }
            }

            NavigationLink(value: WatchRoute.continueListening) {
                Text("Continue Listening")
            }

            NavigationLink(value: WatchRoute.localOnDeck) {
                Label("On Deck", systemImage: "tray.full")
            }

            NavigationLink(value: WatchRoute.watchAudiobooks) {
                Text("Audiobooks")
            }

            NavigationLink(value: WatchRoute.localPlaylists) {
                Label("Playlists", systemImage: "music.note.list")
            }

            NavigationLink(value: WatchRoute.manageDownloads) {
                Text("Manage Downloads")
            }
        }
        .navigationTitle("On This Watch")
    }
}

private struct PhoneSourceSubmenuView: View {
    @EnvironmentObject var watchViewModel: WatchViewModel
    @EnvironmentObject var router: WatchRouter

    var body: some View {
        List {
            if watchViewModel.presentationState.isRemoteEligible {
                Button(action: { router.showPlayer() }) {
                    Label("Now Playing", systemImage: watchViewModel.presentationState.isPlaying ? "play.circle.fill" : "pause.circle.fill")
                }
            }

            NavigationLink(value: WatchRoute.phoneContinueListening) {
                Label("Continue Listening", systemImage: "list.bullet.below.rectangle")
            }

            NavigationLink(value: WatchRoute.phoneOnDeck) {
                Label("On Deck", systemImage: "tray.full")
            }

            NavigationLink(value: WatchRoute.phonePlaylists) {
                Label("Playlists", systemImage: "music.note.list")
            }

            NavigationLink(value: WatchRoute.iPhoneLibrary) {
                Label("Audiobooks", systemImage: "books.vertical")
            }
        }
        .navigationTitle("iPhone")
    }
}

// MARK: - Components

// Enhanced progress bar that shows chapter markers
private struct ChapterAwareProgressBar: View {
    @Environment(\.appAccent) private var appAccent
    let progress: Double
    let chapters: [WatchChapter]
    let totalDuration: Double
    let height: CGFloat
    
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                // Background track
                Capsule()
                    .fill(Color.white.opacity(0.3))
                    .frame(height: height)
                
                // Progress fill
                Capsule()
                    .fill(appAccent)
                    .frame(width: geometry.size.width * progress, height: height)
                
                // Chapter markers
                if !chapters.isEmpty && totalDuration > 0 {
                    ForEach(chapters) { chapter in
                        let chapterPosition = chapter.startTime / totalDuration
                        if chapterPosition > 0.02 && chapterPosition < 0.98 { // Only show markers not at the very edges
                            Rectangle()
                                .fill(Color.primary.opacity(0.6))
                                .frame(width: chapterMarkerWidth, height: chapterMarkerHeight)
                                .position(
                                    x: geometry.size.width * chapterPosition,
                                    y: geometry.size.height / 2
                                )
                        }
                    }
                }
            }
        }
        .frame(height: height)
    }
    
    private var chapterMarkerWidth: CGFloat {
        let screenHeight = WKInterfaceDevice.current().screenBounds.height
        if screenHeight <= 170 { return 1.0 }
        if screenHeight <= 200 { return 1.5 }
        return 2.0
    }
    
    private var chapterMarkerHeight: CGFloat {
        let screenHeight = WKInterfaceDevice.current().screenBounds.height
        if screenHeight <= 170 { return height + 2 }
        if screenHeight <= 200 { return height + 3 }
        return height + 4
    }
}

private struct ProgressRing: View {
    var progress: Double
    var lineWidth: CGFloat = 10
    var diameter: CGFloat = 120

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .frame(width: diameter, height: diameter)

            Circle()
                .trim(from: 0, to: min(1, max(0, progress)))
                .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .foregroundStyle(AngularGradient(gradient: Gradient(colors: [
                    Color.blue,
                    Color.cyan,
                    Color.blue
                ]), center: .center))
                .rotationEffect(.degrees(-90))
                .frame(width: diameter, height: diameter)
                .animation(.linear(duration: 0.25), value: progress)

            if progress > 0 && progress < 1 {
                Circle()
                    .fill(Color.orange)
                    .frame(width: max(6, lineWidth * 0.6), height: max(6, lineWidth * 0.6))
                    .shadow(color: Color.orange.opacity(0.6), radius: 2)
                    .offset(y: -diameter/2)
                    .rotationEffect(.degrees(360 * progress))
            }
        }
    }
}

// MARK: - Helpers
extension Double {
    func formattedHMS() -> String {
        let total = Int(self)
        let hours = total / 3600
        let minutes = (total / 60) % 60
        let seconds = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Shared phone recovery keeps Retry intact and offers a voluntary, file-backed local route.
struct WatchPhoneRecoveryView: View {
    @ObservedObject var viewModel: WatchViewModel
    let message: String
    let onRetry: () -> Void
    var scrolls = true
    @EnvironmentObject private var router: WatchRouter
    @State private var hasPlayableDownloads = false
    @State private var downloadsRefreshID = 0
    @State private var isOpeningDownloads = false

    var body: some View {
        Group {
            if scrolls { ScrollView { recoveryContent } }
            else { recoveryContent }
        }
        .task(id: downloadsRefreshID) {
            if downloadsRefreshID > 0 {
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            }
            let available = await viewModel.hasPlayableLocalDownloads()
            guard !Task.isCancelled else { return }
            hasPlayableDownloads = available
        }
        .onReceive(NotificationCenter.default.publisher(for: .watchFileReceived)) { _ in downloadsRefreshID += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .watchSyncStatusChanged)) { _ in downloadsRefreshID += 1 }
    }

    private var recoveryContent: some View {
        VStack(spacing: 8) {
            Text(message)
                .font(.caption)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Retry", action: onRetry)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("watch.phoneRecovery.retry")
            if hasPlayableDownloads {
                Button {
                    // Revalidate after a possible background deletion; browsing never starts audio.
                    guard !isOpeningDownloads else { return }
                    isOpeningDownloads = true
                    Task { @MainActor in
                        defer { isOpeningDownloads = false }
                        guard await viewModel.hasPlayableLocalDownloads() else {
                            hasPlayableDownloads = false
                            return
                        }
                        viewModel.registerManualModeSelection(.local)
                        router.showLocalLibrary()
                    }
                } label: {
                    Label("On This Watch", systemImage: "applewatch")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isOpeningDownloads)
                .accessibilityHint("Browse downloaded audio. Does not start playback.")
                .accessibilityIdentifier("watch.phoneRecovery.localDownloads")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

}

// Plain icon button without circular stroke, retaining tap target size
private struct PlainIconButton: View {
    let systemName: String
    let size: CGFloat
    var tapPadding: CGFloat = 8
    /// Shows a spinner in place of the icon (same footprint) while something is in progress.
    var isBusy: Bool = false
    var busyLabel: String = "Busy"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if isBusy {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .frame(width: size, height: size)
                        .scaleEffect(0.8)
                        .accessibilityLabel(busyLabel)
                } else {
                    Image(systemName: systemName)
                        .font(.system(size: size, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
            .padding(tapPadding)
            .frame(minWidth: 32, minHeight: 36)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
    }
}
