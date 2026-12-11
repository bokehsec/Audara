//
//  AudiobookRow.swift
//  Audara
//

import SwiftUI

struct AudiobookRow: View {
    private static let activeSyncStates: Set<String> = [
        "preparingsegments", "queued", "transferring", "awaitingconfirmation"
    ]
    private enum RowSyncVisualState {
        case error
        case pending
        case syncing
        case synced
        case enabled
        case disabled
    }

    @ObservedObject var audiobook: Audiobook
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    var onDelete: () -> Void
    var onSyncToggle: () -> Void
    var onRetrySync: () -> Void
    var onMarkComplete: () -> Void
    @Environment(\.appAccent) private var appAccent
    @StateObject private var catalog = AudiobookCatalogViewModel()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Present only in the wide iPad layout: details open beside the list instead of in a sheet.
    @Environment(\.libraryDetailRouter) private var detailRouter
    @State private var isPreparing = false
    @State private var showStopSyncConfirmation = false
    @State private var showErrorSheet = false
    @State private var resolvedArtwork: UIImage?
    @State private var showAudiobookDetail = false
    /// Acknowledge Watch requests before the coordinator publishes transfer state.
    @State private var awaitingSyncStart = false

    var body: some View {
        mainContent
            .martianRowSurface()
            .modifier(SelectedRowHighlight(isSelected: isSelectedInDetail))
            .contextMenu { audiobookMenuItems }
            .accessibilityActions { audiobookMenuItems }
            .task(id: audiobook.objectID) { catalog.observe(audiobook) }
            .onChange(of: catalog.snapshot.syncState) { _, _ in awaitingSyncStart = false }
            .task(id: awaitingSyncStart) {
                guard awaitingSyncStart else { return }
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { awaitingSyncStart = false }
            }
        .sheet(isPresented: $showAudiobookDetail) {
            AudiobookDetailView(
                audiobook: audiobook,
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel
            )
        }
        .alert("Stop Syncing?", isPresented: $showStopSyncConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Stop Syncing", role: .destructive) {
                onSyncToggle()
            }
        } message: {
            Text("Stop syncing \"\(audiobook.title ?? "this audiobook")\" to your Watch?")
        }
        .sheet(isPresented: $showErrorSheet) {
            SyncErrorSheet(
                errorMessage: catalog.snapshot.errorMessage,
                errorCode: catalog.snapshot.errorCode,
                isRetryable: catalog.snapshot.isRetryable,
                onRetry: { showErrorSheet = false; onRetrySync() },
                onStopSync: {
                    showErrorSheet = false
                    WatchSyncCoordinator.shared.cancelTransfer(for: audiobook, deleteOnWatch: false)
                    WatchSyncCoordinator.shared.reconcileState()
                },
                onDismiss: { showErrorSheet = false }
            )
        }
    }

    private var mainContent: some View {
        HStack(alignment: .center, spacing: MartianTheme.Layout.rowContentSpacing) {
            // Artwork and text are one control: the whole row opens Details.
            Button { openDetails() } label: {
                HStack(alignment: .center, spacing: MartianTheme.Layout.rowContentSpacing) {
                    artworkThumbnail
                    VStack(alignment: .leading, spacing: 2) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(audiobook.title ?? "Unknown Title")
                                .font(MartianTheme.Typography.listRowTitle)
                                .foregroundStyle(MartianTheme.textPrimary)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                            if let author = audiobook.author {
                                Text(author).font(MartianTheme.Typography.listRowMeta).foregroundStyle(MartianTheme.textSecondary)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        progressInfo
                        syncStatus
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(rowAccessibilityLabel)
            .accessibilityHint("Opens audiobook details")
            .accessibilityIdentifier("audiobook.details.\(audiobook.playableId)")
            if dynamicTypeSize.isAccessibilitySize {
                Menu {
                    audiobookMenuItems
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(MartianTheme.textSecondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("More options for \(audiobook.title ?? "audiobook")")
                .accessibilityIdentifier("audiobook.actions.\(audiobook.playableId)")
            } else {
                NowPlayingRowMarker(playerViewModel: playerViewModel, playableId: audiobook.playableId)
            }
        }
    }

    private var rowAccessibilityLabel: String {
        var parts = [audiobook.title ?? "Unknown Title"]
        if let author = audiobook.author, !author.isEmpty { parts.append(author) }
        if audiobook.isCompleted { parts.append("Finished") }
        else if audiobook.duration > 0 {
            let remaining = max(0, audiobook.duration - audiobook.currentTime)
            let minutes = Int((remaining / 60).rounded(.up))
            parts.append(minutes >= 60 ? "\(minutes / 60) hours \(minutes % 60) minutes left" : "\(minutes) minutes left")
        }
        return parts.joined(separator: ", ")
    }

    private var syncMenuTitle: String {
        catalog.snapshot.syncState == "error" ? "Watch Sync Error" : (catalog.snapshot.shouldSync ? "Manage Watch Sync" : "Sync to Watch")
    }

    @ViewBuilder private var audiobookMenuItems: some View {
        RowPlayMenuButton(playerViewModel: playerViewModel, playableId: audiobook.playableId,
                          hasProgress: audiobook.hasCatalogResumePosition, onPlay: play)
        Button("Details", systemImage: "info.circle") { openDetails() }
        if FeatureFlags.watchSyncEnabled {
            Button(syncMenuTitle, systemImage: "applewatch") { handleSyncToggleRequested() }
        }
        Button(audiobook.isCompleted ? "Mark Unfinished" : "Mark Finished", systemImage: "checkmark.circle", action: onMarkComplete)
        Button("Remove", systemImage: "trash", role: .destructive, action: onDelete)
    }

    private var isSelectedInDetail: Bool {
        guard let detailRouter, let id = audiobook.id else { return false }
        return detailRouter.selectedAudiobookID == id
    }

    /// Opens details: beside the list on wide iPad windows, otherwise the existing sheet.
    private func openDetails() {
        if let detailRouter, let id = audiobook.id {
            detailRouter.showAudiobook(id)
        } else {
            showAudiobookDetail = true
        }
    }

    private func play() {
        guard !isPreparing, !playerViewModel.isLoading else { return }
        isPreparing = true
        Task { @MainActor in
            defer { isPreparing = false }
            if audiobook.shouldRestartCompletedPlayback || playerViewModel.currentPlayable?.playableId != audiobook.playableId {
                guard await playerViewModel.loadFresh(audiobook, startFromBeginning: audiobook.shouldRestartCompletedPlayback) else { return }
            }
            if !playerViewModel.isPlaying { playerViewModel.play() }
            presentationViewModel.presentFullScreenPlayer()
        }
    }

    private var artworkThumbnail: some View {
        ZStack(alignment: .topLeading) {
            if let uiImage = resolvedArtwork {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: MartianTheme.Layout.rowArtworkSize, height: MartianTheme.Layout.rowArtworkSize)
                    .clipped()
            } else {
                Image(systemName: "book.fill")
                    .font(.title3.weight(.medium))
                    .frame(width: MartianTheme.Layout.rowArtworkSize, height: MartianTheme.Layout.rowArtworkSize)
                    .foregroundColor(MartianTheme.textSecondary)
                    .background(MartianTheme.separator.opacity(0.3))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: MartianTheme.Layout.rowArtworkCornerRadius, style: .continuous))
        .storytellerSourceBadge(catalog.snapshot.isFromStoryteller, size: 24, padding: 4)
        .martianPlayedArtwork(audiobook.isCompleted)
        .task(id: audiobook.objectID) {
            let key = audiobook.objectID.uriRepresentation().absoluteString
            if let cached = ArtworkCache.shared.cachedImageOnly(for: key) {
                resolvedArtwork = cached
                return
            }
            guard let data = audiobook.artwork else { return }
            let (img, _) = await ArtworkCache.shared.prepareImageAndAccentColor(for: key, data: data)
            resolvedArtwork = img
        }
    }

    @ViewBuilder
    private var progressInfo: some View {
        if audiobook.isCompleted {
            completedStatus
        } else {
            VStack(alignment: .leading, spacing: 3) {
                Text(AudiobookTimeRemainingFormatter.string(duration: audiobook.duration, currentTime: audiobook.currentTime))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(MartianTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if audiobook.currentTime > 0 {
                    playbackProgressBar
                }
            }
        }
    }

    private var completedStatus: some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundColor(MartianTheme.statusSuccess)

            Text("Played")
                .font(.caption)
                .fontWeight(.medium)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Played")
    }

    private var playbackProgressBar: some View {
        ProgressView(value: listeningProgress)
            .tint(appAccent)
            .accessibilityLabel("Listening progress")
            .accessibilityValue("\(listeningProgressPercentage)% listened")
    }

    private var listeningProgress: Double {
        if audiobook.isCompleted {
            return 1
        }
        guard audiobook.duration.isFinite, audiobook.duration > 0, audiobook.currentTime.isFinite else {
            return 0
        }
        return min(max(audiobook.currentTime / audiobook.duration, 0), 1)
    }

    private var listeningProgressPercentage: Int {
        Int((listeningProgress * 100).rounded())
    }

    @ViewBuilder
    private var syncStatus: some View {
        if FeatureFlags.watchSyncEnabled && (awaitingSyncStart || catalog.snapshot.shouldSync || catalog.snapshot.onWatch || syncVisualState == .error) {
            Button { handleSyncToggleRequested() } label: {
                Label(syncStatusText, systemImage: preferredSyncIconName)
                    .font(.caption)
                    .foregroundStyle(syncIconColor)
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Watch sync: \(syncStatusText)")
            .accessibilityHint("Manage Watch sync")
        }
    }

    private var syncStatusText: String {
        if awaitingSyncStart { return "Starting sync…" }
        let label = catalog.snapshot.syncDetail ?? syncAccessibilityStateText
        guard syncVisualState == .syncing, catalog.snapshot.syncProgress.isFinite else { return label }
        let percent = Int((min(max(catalog.snapshot.syncProgress, 0), 1) * 100).rounded())
        return "\(label) · \(percent)%"
    }

    private var normalizedSyncState: String {
        catalog.snapshot.syncState
    }

    private var syncVisualState: RowSyncVisualState {
        if normalizedSyncState == "error" {
            return .error
        }
        if Self.activeSyncStates.contains(normalizedSyncState) {
            return .syncing
        }
        if normalizedSyncState == "completed" || catalog.snapshot.onWatch {
            return .synced
        }
        if awaitingSyncStart {
            return .pending
        }
        if catalog.snapshot.shouldSync {
            return .enabled
        }
        return .disabled
    }

    private var syncIconColor: Color {
        switch syncVisualState {
        case .error:
            return MartianTheme.statusError
        case .pending, .syncing:
            return MartianTheme.statusWarning
        case .synced:
            return MartianTheme.statusSuccess
        case .enabled:
            return appAccent
        case .disabled:
            return MartianTheme.statusMuted
        }
    }

    private var preferredSyncIconName: String {
        switch syncVisualState {
        case .error:
            return "applewatch.slash"
        case .pending, .syncing:
            return "applewatch"
        case .synced:
            return "applewatch.radiowaves.left.and.right"
        case .enabled, .disabled:
            return "applewatch"
        }
    }

    private var syncAccessibilityStateText: String {
        switch syncVisualState {
        case .error:
            return "Error"
        case .pending:
            return "Starting sync"
        case .syncing:
            return "Syncing"
        case .synced:
            return "Synced"
        case .enabled:
            return "Enabled"
        case .disabled:
            return "Disabled"
        }
    }

    private func handleSyncToggleRequested() {
        if syncVisualState == .error {
            showErrorSheet = true
            return
        }

        let shouldEnable = !catalog.snapshot.shouldSync
        if shouldEnable {
            awaitingSyncStart = true
            onSyncToggle()
        } else {
            showStopSyncConfirmation = true
        }
    }
}

/// Marks the row whose details show in the wide layout's detail column.
struct SelectedRowHighlight: ViewModifier {
    let isSelected: Bool
    @Environment(\.appAccent) private var appAccent

    func body(content: Content) -> some View {
        content
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: MartianTheme.Layout.rowCornerRadius, style: .continuous)
                        .fill(appAccent.opacity(0.16))
                }
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Storyteller Source Badge

/// Small corner mark on artwork for audiobooks imported from Storyteller.
struct StorytellerSourceBadge: View {
    var size: CGFloat = 24
    @Environment(\.appAccent) private var appAccent

    var body: some View {
        Image(systemName: "text.book.closed.fill")
            .font(.system(size: size * 0.55, weight: .bold))
            .foregroundColor(.white)
            .frame(width: size, height: size)
            .background(
                Circle()
                    .fill(appAccent)
                    .overlay {
                        Circle()
                            .stroke(.white, lineWidth: max(1.5, size * 0.08))
                    }
                    .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
            )
            .accessibilityHidden(true)
    }
}

extension Audiobook {
    /// Older completed records can retain an exact-end position. Catalog Play
    /// restarts those records without changing their completion classification.
    var shouldRestartCompletedPlayback: Bool {
        isCompleted && duration.isFinite && duration > 0 && currentTime.isFinite && currentTime >= duration
    }

    /// Library "Mark Finished" / "Mark Unfinished". Finished parks the position at the end;
    /// unfinished starts the book again from the beginning.
    func setFinishedFromLibrary(_ finished: Bool) {
        isCompleted = finished
        currentTime = finished ? duration : 0
    }

    var hasCatalogResumePosition: Bool {
        currentTime.isFinite && currentTime > 0 && !shouldRestartCompletedPlayback
    }

    /// True when this book was imported from Storyteller (regardless of current sign-in state).
    var isFromStoryteller: Bool {
        externalLink?.provider == ExternalProvider.storyteller.rawValue
    }
}

extension View {
    /// Overlays the Storyteller badge in the artwork's bottom-right corner when `isVisible`.
    func storytellerSourceBadge(_ isVisible: Bool, size: CGFloat = 24, padding: CGFloat = 4) -> some View {
        overlay(alignment: .bottomTrailing) {
            if isVisible {
                StorytellerSourceBadge(size: size)
                    .padding(padding)
            }
        }
    }
}
