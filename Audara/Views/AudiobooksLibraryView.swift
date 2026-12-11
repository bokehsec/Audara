//
//  AudiobooksLibraryView.swift
//  Audara
//
//  Standalone audiobooks library view (extracted from ContentView)
//

import SwiftUI
import CoreData
import os

private let logAudiobooksView = Logger(subsystem: "com.audara.app", category: "ui")

private struct PendingWatchSyncRemoval: Identifiable, Equatable {
    let id: UUID
    let title: String
    let wasOnWatch: Bool
}

struct AudiobooksLibraryView: View {
    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    @ObservedObject var viewModel: LibraryViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    var onImport: () -> Void
    @State private var searchText = ""
    @State private var pendingWatchSyncRemoval: PendingWatchSyncRemoval?
    @State private var pendingRemovalDismissWorkItem: DispatchWorkItem?
    @State private var showingStorytellerImport = false
    @ObservedObject private var storytellerImports = StorytellerImportCoordinator.shared

    /// Storyteller books still being added, shown above the library (hidden while searching).
    private var pendingStorytellerImports: [StorytellerPendingImport] {
        guard FeatureFlags.storytellerEnabled,
              searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return storytellerImports.pendingImports
    }

    private var isUsingDefaultSort: Bool {
        viewModel.sortOption == .lastPlayed
    }

    private var emptyStateView: some View {
        VStack(spacing: MartianTheme.Layout.sectionGap(for: screenClass)) {
            EmptyStateHeading(
                title: "Your Audiobook Library",
                subtitle: "Import an audiobook to start listening."
            )

            EmptyStateChoiceCard(
                icon: "book.closed.fill",
                title: "Import Audiobook",
                subtitle: "Add your own audiobook files",
                accent: appAccent,
                action: onImport
            )
            .accessibilityLabel("Import your first audiobook")
            .accessibilityHint("Opens file picker to select audio files from your device")

            if FeatureFlags.storytellerEnabled {
                EmptyStateChoiceCard(
                    icon: "books.vertical.fill",
                    title: "From Storyteller",
                    subtitle: "Download a book from your Storyteller server",
                    accent: appAccent,
                    action: { showingStorytellerImport = true }
                )
                .accessibilityHint("Opens your Storyteller library")
            }
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
    }

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Audiobooks")
                    .font(MartianTheme.Typography.pageTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .minimumScaleFactor(0.8)

                Spacer()

                if FeatureFlags.storytellerEnabled {
                    Menu {
                        Button {
                            onImport()
                        } label: {
                            Label("From Files", systemImage: "folder")
                        }
                        Button {
                            showingStorytellerImport = true
                        } label: {
                            Label("From Storyteller", systemImage: "books.vertical")
                        }
                    } label: {
                        LibraryHeaderActionIcon(
                            systemImage: "plus",
                            tint: appAccent
                        )
                    }
                    .accessibilityLabel("Add audiobook")
                } else {
                    Button {
                        onImport()
                    } label: {
                        LibraryHeaderActionIcon(
                            systemImage: "plus",
                            tint: appAccent
                        )
                    }
                    .accessibilityLabel("Import audiobook")
                    .accessibilityHint("Opens file picker to select audio files")
                }

                if !viewModel.audiobooks.isEmpty {
                    Menu {
                        ForEach(SortOption.allCases, id: \.self) { option in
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
                    .accessibilityLabel("Sort library")
                    .accessibilityValue(viewModel.sortOption.rawValue)
                }
            }

            PageSearchBar(
                placeholder: "Search audiobooks",
                text: $searchText
            )

            if viewModel.shouldShowFilterControl {
                filterChipRow
            }
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.top, MartianTheme.Layout.topInset(for: screenClass))
        .padding(.bottom, ScrollTitleHeaderLayout.titleBottomSpacing)
    }

    /// Listening-state filter chips. Mirrors the episode list's filter row so
    /// both libraries read the same way; hidden entirely until the library spans
    /// more than one state (see `shouldShowFilterControl`).
    private var filterChipRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LibraryFilter.allCases, id: \.self) { filter in
                    FilterChip(
                        label: filter.rawValue,
                        icon: filter.systemImage,
                        count: viewModel.filterCounts[filter] ?? 0,
                        isSelected: viewModel.filterOption == filter
                    ) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            viewModel.filterOption = filter
                        }
                    }
                }
            }
            .padding(.horizontal, 4)
        }
        .accessibilityLabel("Filter audiobooks")
        .accessibilityValue(viewModel.filterOption.rawValue)
    }

    private var currentFilteredAudiobooks: [Audiobook] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return viewModel.audiobooks }
        return viewModel.audiobooks.filter { audiobook in
            (audiobook.title?.localizedCaseInsensitiveContains(query) ?? false) ||
            (audiobook.author?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func libraryRow(_ audiobook: Audiobook) -> some View {
        AudiobookRow(
            audiobook: audiobook,
            playerViewModel: playerViewModel,
            presentationViewModel: presentationViewModel,
            onDelete: { viewModel.deleteAudiobook(audiobook) },
            onSyncToggle: { toggleSyncToWatch(audiobook) },
            onRetrySync: { retryWatchSync(audiobook) },
            onMarkComplete: { markCompleted(audiobook) }
        )
        .martianStandardListRow()
    }

    /// True when the library has books but the active segment has none — as
    /// opposed to a genuinely empty library, which gets the import prompt.
    private var isShowingEmptySegment: Bool {
        viewModel.audiobooks.isEmpty && viewModel.filterOption != .all
    }

    @ViewBuilder
    private var libraryListView: some View {
        if isShowingEmptySegment {
            EmptySegmentState(filter: viewModel.filterOption)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if currentFilteredAudiobooks.isEmpty && pendingStorytellerImports.isEmpty
                    && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Empty library while an import runs: no "no results" copy without a query.
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if currentFilteredAudiobooks.isEmpty && pendingStorytellerImports.isEmpty {
            PageSearchEmptyState(
                query: searchText,
                message: "Try an audiobook title or author name."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(pendingStorytellerImports) { entry in
                    StorytellerPendingImportRow(
                        entry: entry,
                        phase: storytellerImports.phases[entry.bookID],
                        onCancel: { storytellerImports.cancelImport(bookID: entry.bookID) },
                        onRetry: { storytellerImports.retryPendingImport(bookID: entry.bookID) },
                        onDismiss: { storytellerImports.dismissPendingImport(bookID: entry.bookID) }
                    )
                    .martianSeparatorListRow()
                }

                Section {
                    ForEach(currentFilteredAudiobooks, id: \.objectID) { audiobook in
                        libraryRow(audiobook)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button {
                                markCompleted(audiobook)
                            } label: {
                                Label(
                                    audiobook.isCompleted ? "Mark Unfinished" : "Mark Finished",
                                    systemImage: audiobook.isCompleted ? "arrow.uturn.backward.circle" : "checkmark.circle"
                                )
                            }
                            .tint(MartianTheme.statusSuccess)

                            Button(role: .destructive) {
                                viewModel.deleteAudiobook(audiobook)
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .environment(\.defaultMinListHeaderHeight, 0)
            .martianListScaffold()
            .refreshable {
                viewModel.loadAudiobooks()
            }
        }
    }

    var body: some View {
        ZStack {
            MartianTheme.backgroundGradient
                .ignoresSafeArea()

            // Main content
            VStack(spacing: 0) {
                headerRow

                // The import prompt is only correct for a genuinely empty
                // library. An empty *segment* keeps the list surface (and with
                // it the filter chips) so the user can switch back out of it.
                if viewModel.audiobooks.isEmpty && !viewModel.isImporting && !isShowingEmptySegment
                    && pendingStorytellerImports.isEmpty {
                    emptyStateView
                        .padding(.top, 36)
                    Spacer(minLength: 0)
                } else {
                    libraryListView
                }
            }
            .martianReadableContent()

            // Import progress is presented app-wide by MainTabView, so an import
            // started from Home (or any other tab) stays visible. Rendering it
            // here as well would double up the overlay on this tab.

            if let pendingWatchSyncRemoval {
                VStack {
                    Spacer()
                    WatchSyncUndoBanner(
                        title: pendingWatchSyncRemoval.title,
                        onUndo: { undoWatchSyncRemoval(pendingWatchSyncRemoval) },
                        onDismiss: { dismissWatchSyncRemovalBanner(pendingWatchSyncRemoval.id) }
                    )
                    .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
                    .padding(.bottom, MartianTheme.Layout.miniPlayerClearance)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                .animation(.easeInOut(duration: 0.2), value: pendingWatchSyncRemoval)
            }
        }
        .alert("Import Error", isPresented: Binding(get: { viewModel.importError != nil }, set: { if !$0 { viewModel.importError = nil } })) {
            Button("OK") {
                viewModel.importError = nil
            }
        } message: {
            Text(viewModel.importError ?? "")
        }
        // Only shown for a partial failure; a full success needs no alert (the book is visible).
        .alert("Import Success", isPresented: Binding(get: { viewModel.importSuccess != nil }, set: { if !$0 { viewModel.importSuccess = nil } })) {
            Button("OK") {
                viewModel.importSuccess = nil
            }
        } message: {
            Text(viewModel.importSuccess ?? "")
        }
        .sheet(isPresented: $showingStorytellerImport, onDismiss: { viewModel.loadAudiobooks() }) {
            StorytellerImportView(onImported: { viewModel.loadAudiobooks() })
        }
        .screenLoadTiming("audiobooks")
        .onAppear { viewModel.loadAudiobooks() }
        .onChange(of: presentationViewModel.showFullScreenPlayer) { _, isPresented in
            if !isPresented { viewModel.loadAudiobooks() }
        }
        // A finished Storyteller import leaves the pending list; show its real row.
        .onChange(of: storytellerImports.pendingImports.count) { old, new in
            if new < old { viewModel.loadAudiobooks() }
        }
        .onChange(of: viewModel.sortOption) { _, _ in
            viewModel.loadAudiobooks()
        }
        .onChange(of: viewModel.filterOption) { _, _ in
            viewModel.loadAudiobooks()
        }
        // martianListScaffold makes the inner List show a visible nav bar, which
        // reserves nav-bar space even with only the background hidden — hide the
        // whole bar so the title sits flush at the top like Discover.
        .toolbar(.hidden, for: .navigationBar)
    }

    private func toggleSyncToWatch(_ audiobook: Audiobook) {
        let newValue = !audiobook.shouldSyncToWatch
        let wasOnWatch = audiobook.syncState?.onWatch ?? false
        audiobook.shouldSyncToWatch = newValue

        if newValue {
            if let pending = pendingWatchSyncRemoval, pending.id == audiobook.id {
                undoWatchSyncRemoval(pending)
                return
            }
            if let audiobookId = audiobook.id {
                WatchSyncCoordinator.shared.cancelDeferredDeleteOnWatch(for: audiobookId)
            }
            dismissWatchSyncRemovalBanner(audiobook.id)
            WatchSyncCoordinator.shared.enqueueTransfer(for: audiobook)
            WatchSyncCoordinator.shared.reconcileState()
        } else {
            WatchSyncCoordinator.shared.cancelTransfer(for: audiobook, deleteOnWatch: false)
            WatchSyncCoordinator.shared.scheduleDeferredDeleteOnWatch(for: audiobook)
            showWatchSyncRemovalUndo(for: audiobook, wasOnWatch: wasOnWatch)
            WatchSyncCoordinator.shared.reconcileState()
        }
    }

    private func showWatchSyncRemovalUndo(for audiobook: Audiobook, wasOnWatch: Bool) {
        guard let audiobookId = audiobook.id else { return }

        pendingRemovalDismissWorkItem?.cancel()
        pendingWatchSyncRemoval = PendingWatchSyncRemoval(
            id: audiobookId,
            title: audiobook.title ?? "Audiobook",
            wasOnWatch: wasOnWatch
        )

        let workItem = DispatchWorkItem {
            pendingWatchSyncRemoval = nil
            pendingRemovalDismissWorkItem = nil
        }
        pendingRemovalDismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: workItem)
    }

    private func undoWatchSyncRemoval(_ pending: PendingWatchSyncRemoval) {
        guard let audiobook = viewModel.audiobooks.first(where: { $0.id == pending.id }) else {
            dismissWatchSyncRemovalBanner(pending.id)
            WatchSyncCoordinator.shared.cancelDeferredDeleteOnWatch(for: pending.id)
            return
        }

        WatchSyncCoordinator.shared.cancelDeferredDeleteOnWatch(for: pending.id)
        audiobook.shouldSyncToWatch = true

        if pending.wasOnWatch, let syncState = audiobook.syncState {
            syncState.shouldSync = true
            syncState.state = "completed"
            syncState.progress = 1.0
            syncState.onWatch = true
            syncState.updatedAt = Date()
            do {
                try audiobook.managedObjectContext?.save()
            } catch {
                logAudiobooksView.error("Core Data save failed: \(error)")
            }
        } else {
            WatchSyncCoordinator.shared.enqueueTransfer(for: audiobook)
        }

        WatchSyncCoordinator.shared.reconcileState()
        dismissWatchSyncRemovalBanner(pending.id)
    }

    private func dismissWatchSyncRemovalBanner(_ audiobookId: UUID?) {
        guard audiobookId == nil || pendingWatchSyncRemoval?.id == audiobookId else { return }
        pendingRemovalDismissWorkItem?.cancel()
        pendingRemovalDismissWorkItem = nil
        pendingWatchSyncRemoval = nil
    }

    private func retryWatchSync(_ audiobook: Audiobook) {
        WatchSyncCoordinator.shared.retrySyncAfterError(for: audiobook)
        WatchSyncCoordinator.shared.reconcileState()
    }

    private func markCompleted(_ audiobook: Audiobook) {
        audiobook.setFinishedFromLibrary(!audiobook.isCompleted)
        do { try audiobook.managedObjectContext?.save() } catch { logAudiobooksView.error("Core Data save failed: \(error)") }
        if audiobook.externalLink != nil {
            if audiobook.isCompleted {
                StorytellerProgressBridge.shared.recordCompletion(audiobook)
            } else {
                StorytellerProgressBridge.shared.recordRestart(audiobook)
            }
        }
    }
}

/// Shown when the library has audiobooks but the active filter segment is
/// empty. Distinct from the import prompt, which means the library itself is
/// empty, and from the search empty state, which means the query matched
/// nothing.
private struct EmptySegmentState: View {
    @Environment(\.screenClass) private var screenClass
    let filter: LibraryFilter

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: filter.systemImage)
                .font(.system(size: 40))
                .foregroundColor(MartianTheme.textSecondary)

            Text("No \(filter.rawValue) Audiobooks")
                .font(MartianTheme.Typography.rowTitle)
                .foregroundColor(MartianTheme.textPrimary)

            Text(filter.emptyMessage)
                .font(MartianTheme.Typography.rowDescription)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct WatchSyncUndoBanner: View {
    let title: String
    let onUndo: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "applewatch.slash")
                .font(.body.weight(.semibold))
                .foregroundColor(MartianTheme.textPrimary)
                .frame(width: 28, height: 28)
                .background(MartianTheme.Fill.card, in: Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text("Watch sync off")
                    .font(MartianTheme.Typography.rowTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .lineLimit(1)

                Text(title)
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button("Undo", action: onUndo)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(MartianTheme.textPrimary)
                .buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundColor(MartianTheme.textSecondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: MartianTheme.Layout.rowCornerRadius, style: .continuous)
                .fill(MartianTheme.Fill.overlay)
                .shadow(color: .black.opacity(0.25), radius: 18, x: 0, y: 10)
        )
    }
}
