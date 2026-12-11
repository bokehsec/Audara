//
//  PlaylistLibraryView.swift
//  Audara
//
//  Top-level playlist library and shared playlist UI.
//

import SwiftUI
import CoreData

struct PlaylistLibraryView: View {
    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    @ObservedObject var viewModel: PlaylistViewModel
    @ObservedObject var podcastViewModel: PodcastViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel

    private var isUsingDefaultSort: Bool {
        viewModel.sortOption == .recentlyUpdated
    }

    var body: some View {
        ZStack {
            MartianTheme.backgroundGradient
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerRow

                ScrollViewReader { proxy in
                    List {
                        if viewModel.playlists.isEmpty {
                            emptyStateRow
                        } else {
                            // Built-in playlists are grouped apart from user-made
                            // ones: separation communicates "the app manages these"
                            // more clearly than a per-row badge, and keeps the
                            // user's own playlists intact as a set.
                            if !systemPlaylists.isEmpty {
                                Section {
                                    ForEach(systemPlaylists, id: \.objectID) { playlist in
                                        playlistRow(playlist)
                                    }
                                } header: {
                                    ListeningCarouselSectionHeader(title: "Built-In", systemImage: "") { EmptyView() }
                                }
                            }

                            if !userPlaylists.isEmpty {
                                Section {
                                    ForEach(userPlaylists, id: \.objectID) { playlist in
                                        playlistRow(playlist)
                                    }
                                } header: {
                                    if !systemPlaylists.isEmpty {
                                        ListeningCarouselSectionHeader(title: "Your Playlists", systemImage: "") { EmptyView() }
                                    }
                                }
                            }
                        }
                    }
                    .environment(\.defaultMinListHeaderHeight, 0)
                    .martianListScaffold()
                    .refreshable {
                        viewModel.loadPlaylists()
                    }
                    // A playlist just created (manual or smart) is brought into view.
                    .onChange(of: viewModel.lastCreatedPlaylistID) { _, id in
                        guard let id else { return }
                        Task { @MainActor in
                            await Task.yield()
                            withAnimation { proxy.scrollTo(id, anchor: .center) }
                        }
                    }
                }
            }
            .martianReadableContent()
        }
        .screenLoadTiming("playlists")
        .onAppear { viewModel.activateRowSummaries() }
        .onDisappear { viewModel.deactivateRowSummaries() }
        .toolbar(.hidden, for: .navigationBar)
    }

    private var systemPlaylists: [Playlist] { viewModel.systemPlaylists }

    private var userPlaylists: [Playlist] { viewModel.userPlaylists }

    /// Built-in playlists omit rename/delete — the app owns their identity and
    /// re-seeds them, so deleting one would only make it reappear.
    @ViewBuilder
    private func playlistRow(_ playlist: Playlist) -> some View {
        // The Watch-sync rollup is derived from each episode's
        // EpisodeWatchSyncState, a *related* entity. Observing the Playlist
        // alone never republishes when a transfer completes, so the value is
        // computed here — this view reloads on NSManagedObjectContextDidSave —
        // and handed down as a plain value.
        PlaylistListRow(
            playlist: playlist,
            snapshot: viewModel.rowSnapshots[playlist.objectID],
            artworkPodcasts: viewModel.artworkPodcasts(for: playlist)
        )
        // The link sits behind the row, so the row (not the system disclosure inset) sets the margins.
        .background {
            NavigationLink {
                PlaylistDetailView(
                    playlist: playlist,
                    viewModel: viewModel,
                    podcastViewModel: podcastViewModel,
                    playerViewModel: playerViewModel,
                    presentationViewModel: presentationViewModel
                )
            } label: { EmptyView() }
            .opacity(0)
        }
        .martianStandardListRow()
        .swipeActions {
            if !playlist.isSystemPlaylist {
                Button(role: .destructive) { viewModel.delete(playlist) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
        .contextMenu {
            if !playlist.isSystemPlaylist {
                Button { viewModel.playlistToRename = playlist } label: {
                    Label("Rename", systemImage: "pencil")
                }
                Button(role: .destructive) { viewModel.delete(playlist) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Playlists")
                    .font(MartianTheme.Typography.pageTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .minimumScaleFactor(0.8)

                Spacer()

                Button {
                    viewModel.showCreateSheet = true
                } label: {
                    LibraryHeaderActionIcon(
                        systemImage: "plus",
                        tint: appAccent
                    )
                }
                .accessibilityLabel("Create playlist")

                Menu {
                    ForEach(PlaylistSortOption.allCases, id: \.self) { option in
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
                .accessibilityLabel("Sort playlists")
                .accessibilityValue(viewModel.sortOption.rawValue)
            }

            PageSearchBar(
                placeholder: "Search playlists",
                text: $viewModel.searchText
            )
        }
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .padding(.top, MartianTheme.Layout.topInset(for: screenClass))
        .padding(.bottom, ScrollTitleHeaderLayout.titleBottomSpacing)
    }

    private var emptyStateRow: some View {
        VStack(spacing: 14) {
            Image(systemName: "list.bullet.rectangle.portrait")
                .font(.largeTitle)
                .foregroundColor(MartianTheme.textSecondary)
            Text("No Playlists")
                .font(MartianTheme.Typography.rowTitle)
                .foregroundColor(MartianTheme.textPrimary)
            Text("Create a playlist to group episodes and shows in listening order.")
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
                .multilineTextAlignment(.center)
            Button("New Playlist") {
                viewModel.showCreateSheet = true
            }
            .buttonStyle(.martianPrimary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}

struct PlaylistSheetPresenter: ViewModifier {
    @ObservedObject var playlistViewModel: PlaylistViewModel
    @ObservedObject var podcastViewModel: PodcastViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $playlistViewModel.showCreateSheet) {
                PlaylistCreateTypeSheet(
                    onManual: {
                        playlistViewModel.showCreateSheet = false
                        DispatchQueue.main.async {
                            playlistViewModel.showManualNameSheet = true
                        }
                    },
                    onSmart: {
                        playlistViewModel.showCreateSheet = false
                        DispatchQueue.main.async {
                            playlistViewModel.showCreateSmartSheet = true
                        }
                    }
                )
            }
            .sheet(isPresented: $playlistViewModel.showManualNameSheet) {
                PlaylistNameSheet(title: "New Playlist", actionTitle: "Create") { title in
                    if let playlist = playlistViewModel.createPlaylist(title: title) {
                        playlistViewModel.addItemsTarget = PlaylistAddItemsTarget(playlist: playlist)
                    }
                }
            }
            .sheet(isPresented: $playlistViewModel.showCreateSmartSheet) {
                SmartPlaylistRuleSheet(
                    title: "New Smart Playlist",
                    actionTitle: "Create",
                    podcastViewModel: podcastViewModel
                ) { title, definition in
                    _ = playlistViewModel.createSmartPlaylist(title: title, definition: definition)
                }
            }
            .sheet(item: $playlistViewModel.playlistToRename) { playlist in
                PlaylistNameSheet(title: "Rename Playlist", initialTitle: playlist.displayTitle, actionTitle: "Save") { title in
                    playlistViewModel.rename(playlist, title: title)
                }
            }
            .sheet(item: $playlistViewModel.smartPlaylistToEdit) { playlist in
                SmartPlaylistRuleSheet(
                    title: "Edit Rules",
                    initialTitle: playlist.displayTitle,
                    initialDefinition: playlist.smartDefinition,
                    actionTitle: "Save",
                    podcastViewModel: podcastViewModel
                ) { title, definition in
                    playlistViewModel.rename(playlist, title: title)
                    playlistViewModel.updateSmartPlaylist(playlist, definition: definition)
                }
            }
            .sheet(item: $playlistViewModel.addSource) { source in
                AddToPlaylistSheet(
                    source: source,
                    viewModel: playlistViewModel
                )
            }
            .sheet(item: $playlistViewModel.addItemsTarget) { target in
                PlaylistContentPickerSheet(
                    target: target,
                    playlistViewModel: playlistViewModel,
                    podcastViewModel: podcastViewModel,
                    playerViewModel: playerViewModel,
                    presentationViewModel: presentationViewModel
                )
            }
            .alert("Playlist Error", isPresented: Binding(
                get: { playlistViewModel.errorMessage != nil },
                set: { if !$0 { playlistViewModel.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(playlistViewModel.errorMessage ?? "")
            }
    }
}

extension View {
    func playlistSheets(
        playlistViewModel: PlaylistViewModel,
        podcastViewModel: PodcastViewModel,
        playerViewModel: PlayerViewModel,
        presentationViewModel: PlayerPresentationViewModel
    ) -> some View {
        modifier(
            PlaylistSheetPresenter(
                playlistViewModel: playlistViewModel,
                podcastViewModel: podcastViewModel,
                playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel
            )
        )
    }
}

struct PlaylistNameSheet: View {
    let title: String
    var initialTitle: String = ""
    let actionTitle: String
    let onSubmit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionTitle) {
                        onSubmit(trimmedName)
                        dismiss()
                    }
                    .disabled(trimmedName.isEmpty)
                }
            }
            .onAppear { name = initialTitle }
        }
    }
}

struct PlaylistCreateTypeSheet: View {
    let onManual: () -> Void
    let onSmart: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var appAccent
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack {
            List {
                option(title: "Manual Playlist", detail: "You choose the episodes and the order.",
                       systemImage: "list.bullet") {
                    dismiss()
                    onManual()
                }
                option(title: "Smart Playlist", detail: "Fills itself from rules you set.",
                       systemImage: "wand.and.stars") {
                    dismiss()
                    onSmart()
                }
            }
            .scrollDisabled(true)
            .navigationTitle("New Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        // Sized to its two options; large text sizes get the usual resizable sheet instead.
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.medium, .large] : [.height(250)])
    }

    private func option(title: String, detail: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .foregroundStyle(appAccent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.semibold)).foregroundStyle(MartianTheme.textPrimary)
                    Text(detail).font(.subheadline).foregroundStyle(MartianTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SmartPlaylistRuleSheet: View {
    let title: String
    var initialTitle: String = ""
    var initialDefinition: SmartPlaylistDefinition? = nil
    let actionTitle: String
    @ObservedObject var podcastViewModel: PodcastViewModel
    let onSubmit: (String, SmartPlaylistDefinition) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var appAccent
    @State private var name: String
    @State private var rules: [SmartPlaylistDefinition.Rule]
    @State private var sort: SmartPlaylistDefinition.Sort
    @State private var limit: Int

    init(
        title: String,
        initialTitle: String = "",
        initialDefinition: SmartPlaylistDefinition? = nil,
        actionTitle: String,
        podcastViewModel: PodcastViewModel,
        onSubmit: @escaping (String, SmartPlaylistDefinition) -> Void
    ) {
        let definition = initialDefinition ?? SmartPlaylistDefinition(rules: [
            .init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.new))
        ])
        self.title = title
        self.initialTitle = initialTitle
        self.initialDefinition = initialDefinition
        self.actionTitle = actionTitle
        self.podcastViewModel = podcastViewModel
        self.onSubmit = onSubmit
        _name = State(initialValue: initialTitle)
        _rules = State(initialValue: definition.rules)
        _sort = State(initialValue: definition.sort)
        _limit = State(initialValue: definition.limit)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when any search-term rule has blank text. Prevents saving a
    /// definition that would be rejected by `validate()` at resolve time.
    private var hasEmptySearchTerm: Bool {
        rules.contains { rule in
            if case .searchTerm(let term) = rule.value {
                return term.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                MartianTheme.backgroundGradient
                    .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        nameSection
                        rulesSection
                        if showsSelectedPodcastsSection {
                            selectedPodcastsSection
                        }
                        orderSection
                    }
                    .padding(.horizontal, MartianTheme.Layout.containerHorizontal)
                    .padding(.top, 18)
                    .padding(.bottom, 34)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(MartianTheme.background, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .tint(MartianTheme.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionTitle) {
                        onSubmit(trimmedName, makeDefinition())
                        dismiss()
                    }
                    .disabled(trimmedName.isEmpty || hasEmptySearchTerm)
                    .tint(appAccent)
                }
            }
            .onAppear {
                podcastViewModel.loadPodcastsIfNeeded()
            }
        }
    }

    // MARK: - Sections

    private var nameSection: some View {
        SmartPlaylistEditorSection(title: "Details") {
            HStack(spacing: 12) {
                Image(systemName: "text.cursor")
                    .font(.body.weight(.semibold))
                    .foregroundColor(MartianTheme.textSecondary)
                    .frame(width: 24)

                TextField("Playlist name", text: $name)
                    .font(.body)
                    .foregroundColor(MartianTheme.textPrimary)
                    .textInputAutocapitalization(.words)
                    .submitLabel(.done)
            }
            .padding(.vertical, 14)
        }
    }

    private var rulesSection: some View {
        SmartPlaylistEditorSection(title: "Rules", subtitle: "Match all rules") {
            VStack(spacing: 12) {
                ForEach(rules.indices, id: \.self) { index in
                    if index > 0 {
                        Divider()
                            .overlay(MartianTheme.separator)
                    }
                    ruleRow(for: $rules[index], index: index + 1)
                }

                Button {
                    addRule()
                } label: {
                    Label("Add Rule", systemImage: "plus.circle.fill")
                        .font(.body.weight(.semibold))
                        .foregroundColor(appAccent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, rules.isEmpty ? 0 : 4)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var selectedPodcastsSection: some View {
        SmartPlaylistEditorSection(
            title: "Selected Podcasts",
            subtitle: selectedPodcastCountText
        ) {
            if podcastViewModel.sortedPodcasts.isEmpty {
                Text("Subscribed podcasts will appear here.")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(podcastViewModel.sortedPodcasts.enumerated()), id: \.element.objectID) { index, podcast in
                        if let id = podcast.id {
                            if index > 0 {
                                Divider()
                                    .overlay(MartianTheme.separator)
                            }
                            selectedPodcastRow(podcast, id: id)
                        }
                    }
                }
            }
        }
    }

    private var orderSection: some View {
        SmartPlaylistEditorSection(title: "Order") {
            VStack(spacing: 0) {
                optionRow(
                    title: "Sort",
                    systemImage: "arrow.up.arrow.down",
                    value: sort.displayName
                ) {
                    ForEach(SmartPlaylistDefinition.Sort.allCases, id: \.self) { option in
                        Button {
                            sort = option
                        } label: {
                            menuLabel(option.displayName, isSelected: sort == option)
                        }
                    }
                }

                Divider()
                    .overlay(MartianTheme.separator)

                optionRow(
                    title: "Limit",
                    systemImage: "number",
                    value: "\(limit) Episodes"
                ) {
                    ForEach(SmartPlaylistDefinition.allowedLimits, id: \.self) { value in
                        Button {
                            limit = value
                        } label: {
                            menuLabel("\(value) Episodes", isSelected: limit == value)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Rule Row

    @ViewBuilder
    private func ruleRow(
        for rule: Binding<SmartPlaylistDefinition.Rule>,
        index: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("Rule \(index)")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(MartianTheme.textSecondary)

                Text(rule.wrappedValue.summaryText)
                    .font(.caption)
                    .foregroundColor(MartianTheme.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Button {
                    removeRule(rule.wrappedValue)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.body.weight(.semibold))
                        .foregroundColor(rules.count <= 1 ? MartianTheme.textSecondary : MartianTheme.statusError)
                }
                .disabled(rules.count <= 1)
                .accessibilityLabel("Remove rule")
            }

            HStack(spacing: 10) {
                fieldMenu(for: rule)
                operatorMenu(for: rule)
            }

            valueMenu(for: rule)
        }
        .padding(.vertical, 6)
    }

    private func fieldMenu(for rule: Binding<SmartPlaylistDefinition.Rule>) -> some View {
        Menu {
            ForEach(availableFields(for: rule.wrappedValue), id: \.self) { field in
                Button {
                    setField(field, for: rule)
                } label: {
                    menuLabel(field.displayName, isSelected: rule.wrappedValue.field == field)
                }
            }
        } label: {
            SmartPlaylistMenuPill(
                caption: "Field",
                value: rule.wrappedValue.field.displayName,
                systemImage: "line.3.horizontal.decrease.circle"
            )
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
    }

    private func operatorMenu(for rule: Binding<SmartPlaylistDefinition.Rule>) -> some View {
        Menu {
            ForEach(availableOperators(for: rule.wrappedValue), id: \.self) { op in
                Button {
                    rule.wrappedValue.operator = op
                } label: {
                    menuLabel(op.displayName, isSelected: rule.wrappedValue.operator == op)
                }
            }
        } label: {
            SmartPlaylistMenuPill(
                caption: "Operator",
                value: rule.wrappedValue.operator.displayName,
                systemImage: "equal.circle"
            )
        }
        .buttonStyle(.plain)
        // Operators are short ("is", "is not"): leave the width to the Field value.
        .frame(width: 140)
    }

    @ViewBuilder
    private func valueMenu(for rule: Binding<SmartPlaylistDefinition.Rule>) -> some View {
        switch rule.wrappedValue.field {
        case .searchTerm:
            searchTermControls(for: rule)
        case .season:
            seasonControls(for: rule)
        case .episodeStatus, .podcast, .releaseDate:
            Menu {
                valueMenuItems(for: rule)
            } label: {
                SmartPlaylistMenuPill(
                    caption: "Value",
                    value: valueDisplayName(for: rule.wrappedValue),
                    systemImage: valueSystemImage(for: rule.wrappedValue.field)
                )
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func valueMenuItems(for rule: Binding<SmartPlaylistDefinition.Rule>) -> some View {
        switch rule.wrappedValue.field {
        case .episodeStatus:
            ForEach(SmartPlaylistDefinition.EpisodeStatus.allCases.filter { $0 != .all }, id: \.self) { status in
                Button {
                    rule.wrappedValue.value = .episodeStatus(status)
                } label: {
                    menuLabel(status.displayName, isSelected: episodeStatusValue(for: rule.wrappedValue) == status)
                }
            }
        case .podcast:
            ForEach(SmartPlaylistDefinition.ShowScope.Kind.allCases, id: \.self) { kind in
                Button {
                    setPodcastScopeKind(kind, for: rule)
                } label: {
                    menuLabel(scopeKindDisplayName(kind), isSelected: podcastScopeKind(for: rule.wrappedValue) == kind)
                }
            }
        case .releaseDate:
            ForEach(SmartPlaylistDefinition.ReleaseWindow.allCases.filter { $0 != .any }, id: \.self) { window in
                Button {
                    rule.wrappedValue.value = .releaseWindow(window)
                } label: {
                    menuLabel(window.displayName, isSelected: releaseWindowValue(for: rule.wrappedValue) == window)
                }
            }
        case .searchTerm, .season:
            // Rendered by searchTermControls / seasonControls; not menu-driven.
            EmptyView()
        }
    }

    // MARK: - Search Term & Season Controls

    @ViewBuilder
    private func searchTermControls(for rule: Binding<SmartPlaylistDefinition.Rule>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.callout.weight(.semibold))
                    .foregroundColor(MartianTheme.textSecondary)
                    .frame(width: 20)

                TextField("Search term", text: searchTermBinding(for: rule))
                    .font(.callout.weight(.semibold))
                    .foregroundColor(MartianTheme.textPrimary)
                    .textInputAutocapitalization(.none)
                    .autocorrectionDisabled(true)
                    .submitLabel(.done)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(MartianTheme.Fill.picker)
            )

            Menu {
                ForEach(SmartPlaylistDefinition.SearchTermValue.Target.allCases, id: \.self) { target in
                    Button {
                        setSearchTermTarget(target, for: rule)
                    } label: {
                        menuLabel(target.displayName, isSelected: searchTermTarget(for: rule.wrappedValue) == target)
                    }
                }
            } label: {
                SmartPlaylistMenuPill(
                    caption: "Search in",
                    value: searchTermTarget(for: rule.wrappedValue).displayName,
                    systemImage: "text.magnifyingglass"
                )
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func seasonControls(for rule: Binding<SmartPlaylistDefinition.Rule>) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "rectangle.stack.fill")
                .font(.callout.weight(.semibold))
                .foregroundColor(MartianTheme.textSecondary)
                .frame(width: 20)

            Stepper(value: seasonBinding(for: rule), in: 0...999) {
                Text("Season \(seasonValue(for: rule.wrappedValue))")
                    .font(.callout.weight(.semibold))
                    .foregroundColor(MartianTheme.textPrimary)
            }
            .tint(appAccent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MartianTheme.Fill.picker)
        )
    }

    @ViewBuilder
    private func optionRow<Items: View>(
        title: String,
        systemImage: String,
        value: String,
        @ViewBuilder items: () -> Items
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundColor(MartianTheme.textSecondary)
                .frame(width: 24)

            Text(title)
                .font(.body)
                .foregroundColor(MartianTheme.textPrimary)

            Spacer()

            Menu {
                items()
            } label: {
                HStack(spacing: 6) {
                    Text(value)
                        .font(.body.weight(.medium))
                        .foregroundColor(appAccent)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.bold))
                        .foregroundColor(appAccent)
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private func selectedPodcastRow(_ podcast: Podcast, id: UUID) -> some View {
        Button {
            togglePodcast(id)
        } label: {
            HStack(spacing: 12) {
                PodcastArtworkThumbnail(
                    cacheKey: podcast.id?.uuidString ?? podcast.objectID.uriRepresentation().absoluteString,
                    artworkData: podcast.artworkData,
                    artworkURL: podcast.artworkURL,
                    size: 40,
                    cornerRadius: 8,
                    showsFavoriteBadge: podcast.isFavorite
                )

                Text(podcast.title ?? "Unknown Podcast")
                    .font(MartianTheme.Typography.rowTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Spacer()

                Image(systemName: selectedPodcastIDs.contains(id) ? "checkmark.circle.fill" : "circle")
                    .font(.title3.weight(.semibold))
                    .foregroundColor(selectedPodcastIDs.contains(id) ? MartianTheme.statusSuccess : MartianTheme.textSecondary)
            }
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func menuLabel(_ title: String, isSelected: Bool) -> some View {
        if isSelected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    // MARK: - Helpers

    private var selectedPodcastCountText: String {
        let count = selectedPodcastIDs.count
        switch count {
        case 0: return "No podcasts selected"
        case 1: return "1 podcast selected"
        default: return "\(count) podcasts selected"
        }
    }

    private func availableFields(for rule: SmartPlaylistDefinition.Rule) -> [SmartPlaylistDefinition.Field] {
        let otherHasPodcast = rules.contains { $0.id != rule.id && $0.field == .podcast }
        return otherHasPodcast
            ? SmartPlaylistDefinition.Field.allCases.filter { $0 != .podcast }
            : SmartPlaylistDefinition.Field.allCases
    }

    private func availableOperators(for rule: SmartPlaylistDefinition.Rule) -> [SmartPlaylistDefinition.Operator] {
        let fieldOps = SmartPlaylistDefinition.Operator.valid(for: rule.field)
        // Disallow isNot + selectedPodcastIDs (v1 restriction per plan §4)
        if rule.field == .podcast,
           case .showScope(let scope) = rule.value,
           scope.kind == .selectedPodcastIDs {
            return fieldOps.filter { $0 != .isNot }
        }
        return fieldOps
    }

    private func defaultValue(for field: SmartPlaylistDefinition.Field) -> SmartPlaylistDefinition.RuleValue {
        switch field {
        case .episodeStatus: return .episodeStatus(.new)
        case .podcast: return .showScope(.allShows)
        case .releaseDate: return .releaseWindow(.last30Days)
        case .searchTerm: return .searchTerm(SmartPlaylistDefinition.SearchTermValue(text: "", target: .anywhere))
        case .season: return .season(1)
        }
    }

    private func setField(
        _ field: SmartPlaylistDefinition.Field,
        for rule: Binding<SmartPlaylistDefinition.Rule>
    ) {
        rule.wrappedValue.field = field
        let validOps = SmartPlaylistDefinition.Operator.valid(for: field)
        if !validOps.contains(rule.wrappedValue.operator) {
            rule.wrappedValue.operator = validOps.first ?? .is_
        }
        rule.wrappedValue.value = defaultValue(for: field)
    }

    private func setPodcastScopeKind(
        _ newKind: SmartPlaylistDefinition.ShowScope.Kind,
        for rule: Binding<SmartPlaylistDefinition.Rule>
    ) {
        let currentIDs: [UUID]
        if case .showScope(let scope) = rule.wrappedValue.value {
            currentIDs = scope.podcastIDs
        } else {
            currentIDs = []
        }

        rule.wrappedValue.value = .showScope(
            SmartPlaylistDefinition.ShowScope(kind: newKind, podcastIDs: currentIDs)
        )

        if newKind == .selectedPodcastIDs && rule.wrappedValue.operator == .isNot {
            rule.wrappedValue.operator = .is_
        }
    }

    private func episodeStatusValue(for rule: SmartPlaylistDefinition.Rule) -> SmartPlaylistDefinition.EpisodeStatus {
        if case .episodeStatus(let status) = rule.value { return status }
        return .new
    }

    private func releaseWindowValue(for rule: SmartPlaylistDefinition.Rule) -> SmartPlaylistDefinition.ReleaseWindow {
        if case .releaseWindow(let window) = rule.value { return window }
        return .last30Days
    }

    private func podcastScopeKind(for rule: SmartPlaylistDefinition.Rule) -> SmartPlaylistDefinition.ShowScope.Kind {
        if case .showScope(let scope) = rule.value { return scope.kind }
        return .allShows
    }

    // MARK: - Search Term & Season Value Accessors

    private func searchTermBinding(for rule: Binding<SmartPlaylistDefinition.Rule>) -> Binding<String> {
        Binding(
            get: {
                if case .searchTerm(let term) = rule.wrappedValue.value { return term.text }
                return ""
            },
            set: { newValue in
                if case .searchTerm(var term) = rule.wrappedValue.value {
                    term.text = newValue
                    rule.wrappedValue.value = .searchTerm(term)
                }
            }
        )
    }

    private func seasonBinding(for rule: Binding<SmartPlaylistDefinition.Rule>) -> Binding<Int> {
        Binding(
            get: {
                if case .season(let number) = rule.wrappedValue.value { return number }
                return 1
            },
            set: { newValue in
                let clamped = max(0, min(999, newValue))
                rule.wrappedValue.value = .season(clamped)
            }
        )
    }

    private func searchTermTarget(for rule: SmartPlaylistDefinition.Rule) -> SmartPlaylistDefinition.SearchTermValue.Target {
        if case .searchTerm(let term) = rule.value { return term.target }
        return .anywhere
    }

    private func setSearchTermTarget(
        _ target: SmartPlaylistDefinition.SearchTermValue.Target,
        for rule: Binding<SmartPlaylistDefinition.Rule>
    ) {
        if case .searchTerm(var term) = rule.wrappedValue.value {
            term.target = target
            rule.wrappedValue.value = .searchTerm(term)
        }
    }

    private func seasonValue(for rule: SmartPlaylistDefinition.Rule) -> Int {
        if case .season(let number) = rule.value { return number }
        return 1
    }

    private func valueDisplayName(for rule: SmartPlaylistDefinition.Rule) -> String {
        switch rule.value {
        case .episodeStatus(let status):
            return status.displayName
        case .showScope(let scope):
            return scope.displayName
        case .releaseWindow(let window):
            return window.displayName
        case .searchTerm(let term):
            return term.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Enter search term"
                : "\"\(term.text)\""
        case .season(let number):
            return "Season \(number)"
        }
    }

    private func valueSystemImage(for field: SmartPlaylistDefinition.Field) -> String {
        switch field {
        case .episodeStatus: return "circle.dashed.inset.filled"
        case .podcast: return "antenna.radiowaves.left.and.right"
        case .releaseDate: return "calendar"
        case .searchTerm: return "magnifyingglass"
        case .season: return "rectangle.stack.fill"
        }
    }

    private func scopeKindDisplayName(_ kind: SmartPlaylistDefinition.ShowScope.Kind) -> String {
        switch kind {
        case .allShows: return "All Podcasts"
        case .favoriteShows: return "Favorite Podcasts"
        case .selectedPodcastIDs: return "Selected Podcasts"
        }
    }

    // MARK: - Selected Podcasts

    private var showsSelectedPodcastsSection: Bool {
        guard let rule = rules.first(where: { $0.field == .podcast }),
              case .showScope(let scope) = rule.value else { return false }
        return scope.kind == .selectedPodcastIDs
    }

    private var selectedPodcastIDs: Set<UUID> {
        guard let rule = rules.first(where: { $0.field == .podcast }),
              case .showScope(let scope) = rule.value else { return [] }
        return Set(scope.podcastIDs)
    }

    private func togglePodcast(_ id: UUID) {
        guard let index = rules.firstIndex(where: { $0.field == .podcast }) else { return }
        guard case .showScope(let scope) = rules[index].value else { return }
        var ids = scope.podcastIDs
        if ids.contains(id) {
            ids.removeAll { $0 == id }
        } else {
            ids.append(id)
        }
        rules[index].value = .showScope(
            SmartPlaylistDefinition.ShowScope(kind: .selectedPodcastIDs, podcastIDs: ids)
        )
    }

    // MARK: - Rule List Actions

    private func addRule() {
        rules.append(SmartPlaylistDefinition.Rule(
            field: .episodeStatus,
            operator: .is_,
            value: .episodeStatus(.new)
        ))
    }

    private func removeRule(_ rule: SmartPlaylistDefinition.Rule) {
        rules.removeAll { $0.id == rule.id }
    }

    private func makeDefinition() -> SmartPlaylistDefinition {
        let sanitizedRules = rules.map { rule -> SmartPlaylistDefinition.Rule in
            var r = rule
            if case .searchTerm(var term) = r.value {
                term.text = term.text.trimmingCharacters(in: .whitespacesAndNewlines)
                r.value = .searchTerm(term)
            }
            return r
        }
        return SmartPlaylistDefinition(
            rules: sanitizedRules,
            sort: sort,
            limit: limit
        ).normalized()
    }
}

private struct SmartPlaylistEditorSection<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    let content: Content

    init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(MartianTheme.textSecondary)
                Spacer()
                if let subtitle {
                    Text(subtitle)
                        .font(.caption.weight(.medium))
                        .foregroundColor(MartianTheme.textSecondary)
                }
            }
            .padding(.horizontal, 4)

            content
                .padding(.horizontal, MartianTheme.Layout.contentHorizontal)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: MartianTheme.Layout.rowCornerRadius, style: .continuous)
                        .fill(MartianTheme.Fill.tray)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: MartianTheme.Layout.rowCornerRadius, style: .continuous)
                        .stroke(MartianTheme.separator, lineWidth: 0.5)
                }
        }
    }
}

private struct SmartPlaylistMenuPill: View {
    let caption: String
    let value: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.callout.weight(.semibold))
                .foregroundColor(MartianTheme.textSecondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(caption)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(MartianTheme.textSecondary)
                    .lineLimit(1)
                Text(value)
                    .font(.callout.weight(.semibold))
                    .foregroundColor(MartianTheme.textPrimary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.82)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.bold))
                .foregroundColor(MartianTheme.textSecondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MartianTheme.Fill.picker)
        )
    }
}

struct AddToPlaylistSheet: View {
    let source: PlaylistAddSource
    @ObservedObject var viewModel: PlaylistViewModel
    @Environment(\.dismiss) private var dismiss
    /// Which playlists already hold `source`, worked out on appear and after each toggle
    /// rather than inside the row bodies.
    @State private var containingPlaylistIDs: Set<NSManagedObjectID> = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        if let playlist = viewModel.createPlaylist(title: source.title) {
                            viewModel.toggle(source, in: playlist)
                            refreshContaining()
                        }
                    } label: {
                        Label("New Playlist", systemImage: "plus")
                    }
                }

                Section {
                    ForEach(viewModel.manualPlaylists) { playlist in
                        Button {
                            viewModel.toggle(source, in: playlist)
                            refreshContaining()
                        } label: {
                            HStack {
                                PlaylistArtworkView(
                                    playlist: playlist,
                                    size: 36,
                                    preparedPodcasts: viewModel.artworkPodcasts(for: playlist)
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(playlist.displayTitle)
                                        .foregroundColor(MartianTheme.textPrimary)
                                    Text(itemCountText(for: playlist))
                                        .font(MartianTheme.Typography.rowMeta)
                                        .foregroundColor(MartianTheme.textSecondary)
                                }
                                Spacer()
                                if containingPlaylistIDs.contains(playlist.objectID) {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(MartianTheme.statusSuccess)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                viewModel.activateRowSummaries(client: "add-to-playlist")
                viewModel.loadPlaylists()
                refreshContaining()
            }
            .onDisappear { viewModel.deactivateRowSummaries(client: "add-to-playlist") }
        }
    }

    private func itemCountText(for playlist: Playlist) -> String {
        guard let count = viewModel.rowSnapshots[playlist.objectID]?.itemCount else { return "…" }
        return "\(count) \(count == 1 ? "item" : "items")"
    }

    private func refreshContaining() {
        containingPlaylistIDs = Set(viewModel.manualPlaylists.filter { viewModel.contains(source, in: $0) }.map(\.objectID))
    }
}

struct PlaylistContentPickerSheet: View {
    let target: PlaylistAddItemsTarget
    @ObservedObject var playlistViewModel: PlaylistViewModel
    @ObservedObject var podcastViewModel: PodcastViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    init(
        target: PlaylistAddItemsTarget,
        playlistViewModel: PlaylistViewModel,
        podcastViewModel: PodcastViewModel,
        playerViewModel: PlayerViewModel,
        presentationViewModel: PlayerPresentationViewModel
    ) {
        self.target = target
        self.playlistViewModel = playlistViewModel
        self.podcastViewModel = podcastViewModel
        self.playerViewModel = playerViewModel
        self.presentationViewModel = presentationViewModel
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Search shows or episodes", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                content
            }
            .martianListScaffold()
            .navigationTitle("Add Content")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                podcastViewModel.loadPodcastsIfNeeded()
                playlistViewModel.loadPlaylists()
            }
            .onChange(of: query) { _, newValue in
                podcastViewModel.schedulePlaylistContentSearch(for: newValue, debounce: 0.35)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if trimmedQuery.isEmpty {
            subscribedShowsContent
        } else if podcastViewModel.isSearchingPlaylistContent {
            PlaylistSearchLoadingRow()
        } else {
            let results = podcastViewModel.playlistContentSearchResults
            if results.podcasts.isEmpty && results.episodes.isEmpty {
                addItemsEmptyRow(
                    title: "No Results",
                    message: "Try a show title, creator, or episode title."
                )
            } else {
                if !results.podcasts.isEmpty {
                    showsSection(title: "Shows", podcasts: results.podcasts)
                }
                if !results.episodes.isEmpty {
                    episodesSection(title: "Episodes", episodes: results.episodes)
                }
            }
        }
    }

    @ViewBuilder
    private var subscribedShowsContent: some View {
        if podcastViewModel.sortedPodcasts.isEmpty {
            addItemsEmptyRow(
                title: "No Subscribed Shows",
                message: "Subscribed podcasts will appear here."
            )
        } else {
            showsSection(title: "Subscribed Shows", podcasts: podcastViewModel.sortedPodcasts)
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @ViewBuilder
    private func showsSection(
        title: String,
        podcasts: [Podcast]
    ) -> some View {
        Section(title) {
            ForEach(podcasts) { podcast in
                NavigationLink {
                    PodcastPreviewView(
                        podcast: podcast,
                        podcastViewModel: podcastViewModel,
                        playerViewModel: playerViewModel,
                        presentationViewModel: presentationViewModel,
                        playlistTarget: target.playlist
                    )
                } label: {
                    PlaylistContentShowRow(
                        podcast: podcast,
                        isSelected: playlistViewModel.contains(.podcast(podcast), in: target.playlist)
                    )
                }
                .martianSeparatorListRow()
            }
        }
    }

    private func episodesSection(title: String, episodes: [Episode]) -> some View {
        Section(title) {
            ForEach(episodes) { episode in
                Button {
                    playlistViewModel.toggle(.episode(episode), in: target.playlist)
                } label: {
                    PlaylistContentEpisodeRow(
                        episode: episode,
                        isSelected: playlistViewModel.contains(.episode(episode), in: target.playlist)
                    )
                }
                .buttonStyle(.plain)
                .martianSeparatorListRow()
            }
        }
    }

    private func addItemsEmptyRow(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(MartianTheme.Typography.rowTitle)
                .foregroundColor(MartianTheme.textPrimary)
            Text(message)
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}

private struct PlaylistSearchLoadingRow: View {
    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("Searching...")
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}

private struct PlaylistContentShowRow: View {
    @ObservedObject var podcast: Podcast
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            PodcastArtworkThumbnail(
                cacheKey: podcast.id?.uuidString ?? podcast.objectID.uriRepresentation().absoluteString,
                artworkData: podcast.artworkData,
                artworkURL: podcast.artworkURL,
                size: 44,
                cornerRadius: 8,
                showsFavoriteBadge: podcast.isFavorite
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(podcast.title ?? "Unknown Podcast")
                    .font(MartianTheme.Typography.rowTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                if let author = podcast.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
                    Text(author)
                        .font(MartianTheme.Typography.rowMeta)
                        .foregroundColor(MartianTheme.textSecondary)
                }
            }

            Spacer()

            if isSelected {
                Image(systemName: "checkmark")
                    .foregroundColor(MartianTheme.statusSuccess)
            }
        }
        .martianRowSurface()
    }
}

private struct PlaylistContentEpisodeRow: View {
    @ObservedObject var episode: Episode
    let isSelected: Bool
    var isIndented = false

    var body: some View {
        HStack(spacing: 12) {
            if isIndented {
                Spacer()
                    .frame(width: 22)
            }

            if let podcast = episode.podcast {
                let artwork = EpisodeArtworkSelection.resolve(for: episode)
                PodcastArtworkThumbnail(
                    cacheKey: podcast.id?.uuidString ?? episode.objectID.uriRepresentation().absoluteString,
                    artworkData: artwork.showData,
                    artworkURL: artwork.showURL,
                    episodeArtworkURL: artwork.episodeURL,
                    size: 44,
                    cornerRadius: 8,
                    showsFavoriteBadge: podcast.isFavorite
                )
                .adSkipBadge(episodeID: episode.id, size: 16, padding: 1)
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(MartianTheme.Fill.picker)
                    .frame(width: 44, height: 44)
                    .overlay {
                        Image(systemName: "waveform")
                            .foregroundColor(MartianTheme.textSecondary)
                    }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(episode.title ?? "Unknown Episode")
                    .font(MartianTheme.Typography.rowTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .lineLimit(2)
                Text(episode.podcast?.title ?? "Podcast")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
            }

            Spacer()

            if isSelected {
                Image(systemName: "checkmark")
                    .foregroundColor(MartianTheme.statusSuccess)
            } else {
                Text("Add")
                    .font(MartianTheme.Typography.chip)
                    .foregroundColor(MartianTheme.textSecondary)
            }
        }
        .martianRowSurface()
        .martianPlayedState(episode.isPlayed)
    }
}

private struct PlaylistArtworkView: View {
    let playlist: Playlist
    let size: CGFloat
    var preparedPodcasts: [Podcast]? = nil

    private var podcasts: [Podcast] {
        Array((preparedPodcasts ?? playlist.artworkPodcasts).prefix(4))
    }

    var body: some View {
        let podcasts = self.podcasts
        if podcasts.isEmpty {
            placeholderTile
        } else if podcasts.count == 1 {
            PodcastArtworkThumbnail(
                cacheKey: podcasts[0].id?.uuidString ?? playlist.objectID.uriRepresentation().absoluteString,
                artworkData: podcasts[0].artworkData,
                artworkURL: podcasts[0].artworkURL,
                size: size,
                cornerRadius: 8,
                placeholderSymbolName: "list.bullet.rectangle.portrait",
                placeholderSymbolFont: .body,
                showsFavoriteBadge: !playlist.isSmartPlaylist && podcasts[0].isFavorite
            )
        } else {
            collageGrid(podcasts: podcasts)
        }
    }

    private var placeholderTile: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(MartianTheme.Fill.picker)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "list.bullet.rectangle.portrait")
                    .foregroundColor(MartianTheme.textSecondary)
            }
    }

    private func collageGrid(podcasts: [Podcast]) -> some View {
        let gap: CGFloat = 2
        let cell = (size - gap) / 2
        var cells: [Podcast?] = Array(podcasts.prefix(4))
        while cells.count < 4 {
            cells.append(nil)
        }
        return VStack(spacing: gap) {
            HStack(spacing: gap) {
                collageCell(cells[0], cellSize: cell)
                collageCell(cells[1], cellSize: cell)
            }
            HStack(spacing: gap) {
                collageCell(cells[2], cellSize: cell)
                collageCell(cells[3], cellSize: cell)
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private func collageCell(_ podcast: Podcast?, cellSize: CGFloat) -> some View {
        if let podcast {
            PodcastArtworkThumbnail(
                cacheKey: podcast.id?.uuidString ?? podcast.objectID.uriRepresentation().absoluteString,
                artworkData: podcast.artworkData,
                artworkURL: podcast.artworkURL,
                size: cellSize,
                cornerRadius: 0,
                clipShape: AnyShape(Rectangle()),
                showsFavoriteBadge: !playlist.isSmartPlaylist && podcast.isFavorite
            )
        } else {
            Rectangle()
                .fill(MartianTheme.Fill.picker)
                .frame(width: cellSize, height: cellSize)
        }
    }
}

private struct PlaylistListRow: View {
    @ObservedObject var playlist: Playlist
    /// Passed in rather than read off `playlist` so the row re-renders when an
    /// episode's sync state changes — see the call site for why.
    let snapshot: PlaylistRowSnapshot?
    let artworkPodcasts: [Podcast]

    var body: some View {
        HStack(spacing: MartianTheme.Layout.rowContentSpacing) {
            PlaylistArtworkView(playlist: playlist, size: MartianTheme.Layout.rowArtworkSize, preparedPodcasts: artworkPodcasts)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.displayTitle)
                    .font(MartianTheme.Typography.listRowTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .lineLimit(2)
                Text(summary)
                    .font(MartianTheme.Typography.listRowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                    .lineLimit(1)
                if playlist.syncToWatch {
                    PlaylistWatchSyncIndicator(progress: snapshot?.watchSyncProgress ?? .notSyncing)
                }
                PinePodsSkipAdsPlaylistIndicator(playlist: playlist)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundColor(MartianTheme.textSecondary.opacity(0.7))
                .accessibilityHidden(true)
        }
        .frame(minHeight: MartianTheme.Layout.rowArtworkSize)
        .martianRowSurface()
        .contentShape(Rectangle())
    }

    /// Meta line: "Smart · 8 episodes · 6h".
    ///
    /// The content type is spelled out rather than encoded in a trailing glyph —
    /// it reads at a glance, survives Dynamic Type, and is picked up by
    /// VoiceOver without needing a separate label. Playlists are single-type, so
    /// naming the type here is unambiguous.
    private var summary: String {
        guard let snapshot else { return "Loading…" }
        let count = "\(snapshot.itemCount) \(snapshot.itemCount == 1 ? "episode" : "episodes")"
        let prefix = playlist.isSmartPlaylist ? "Smart · " : ""
        if let duration = snapshot.knownDuration {
            return "\(prefix)\(count) · \(PlaylistFormatting.duration(duration))"
        }
        return "\(prefix)\(count) · -"
    }
}

/// Compact watch-sync status shown beneath a playlist's meta line.
///
/// Reads as a quiet grey glyph + label; the label goes green once every episode is on
/// the Watch, stays secondary while transferring ("3 of 5 on Watch"), and warning-tinted
/// if an episode failed to sync.
private struct PlaylistWatchSyncIndicator: View {
    let progress: PlaylistWatchSyncProgress

    var body: some View {
        if let label = progress.shortLabel {
            HStack(spacing: 4) {
                Image(systemName: iconName)
                    .font(.caption2.weight(.semibold))
                Text(label)
                    .font(MartianTheme.Typography.rowMeta)
            }
            .foregroundColor(tint)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Apple Watch sync: \(label)")
        }
    }

    private var iconName: String {
        switch progress {
        case .failed:
            return "exclamationmark.triangle.fill"
        default:
            return "applewatch"
        }
    }

    private var tint: Color {
        switch progress {
        case .empty, .complete:
            return MartianTheme.statusSuccess
        case .syncing:
            return MartianTheme.textSecondary
        case .failed:
            return MartianTheme.statusWarning
        case .notSyncing:
            return MartianTheme.textSecondary
        }
    }
}

private struct PlaylistDetailView: View {
    @ObservedObject var playlist: Playlist
    @ObservedObject var viewModel: PlaylistViewModel
    @ObservedObject var podcastViewModel: PodcastViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var selectedEpisode: Episode?
    @State private var selectedItem: PlaylistItem?
    @State private var selectedPodcast: Podcast?
    @State private var isPreparing = false
    @State private var preparingID: NSManagedObjectID?

    /// Built off the main thread by the view model; nil until the first build lands.
    private var detail: PlaylistDetailState? { viewModel.detailState(for: playlist) }

    var body: some View {
        List {
            header
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets())

            actionButtonsRow
                .martianStandardListRow(artworkSize: 0)

            playlistItemsContent
        }
        .martianListScaffold()
        .martianReadableContent()
        .navigationTitle(playlist.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { viewModel.activateDetail(for: playlist) }
        .onDisappear { viewModel.deactivateDetail(for: playlist) }
        .sheet(item: $selectedEpisode) { episode in
            EpisodePreviewView(
                episode: episode, playerViewModel: playerViewModel,
                presentationViewModel: presentationViewModel, bottomClearance: 0,
                onPlay: {
                    selectedEpisode = nil
                    if let item = selectedItem { play(item) }
                    else { play(episode) }
                },
                onClose: { selectedEpisode = nil }
            )
            .presentationDetents([.large])
        }
        .navigationDestination(item: $selectedPodcast) { podcast in
            PodcastDetailView(source: .subscribed(podcast), podcastViewModel: podcastViewModel,
                              playerViewModel: playerViewModel, presentationViewModel: presentationViewModel)
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if !playlist.isSmartPlaylist {
                    EditButton()
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                playlistMenu
            }
        }
    }

    @ViewBuilder
    private var playlistItemsContent: some View {
        if playlist.isSmartPlaylist {
            smartPlaylistItemsContent
        } else {
            manualPlaylistItemsContent
        }
    }

    @ViewBuilder
    private var manualPlaylistItemsContent: some View {
        if let rows = detail?.liveRows {
            if rows.isEmpty {
                emptyPlaylistRow
            } else {
                ForEach(rows) { row in
                    playlistItemRow(row.item, duration: row.duration)
                }
                .onMove { source, destination in
                    viewModel.reorderItems(in: playlist, from: source, to: destination)
                }
            }
        }
    }

    @ViewBuilder
    private var smartPlaylistItemsContent: some View {
        smartPlaylistChipSummary
        Group {
            if let episodes = detail?.liveEpisodes {
                if episodes.isEmpty {
                    emptySmartPlaylistRow
                } else {
                    ForEach(episodes) { episode in
                        smartEpisodeRow(episode)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var smartPlaylistChipSummary: some View {
        if let definition = playlist.smartDefinition, !definition.rules.isEmpty {
            // Chips size to their text, so a wrapping flow (not fixed-width grid cells) avoids overlap.
            RuleChipFlowLayout(spacing: 6) {
                ForEach(definition.rules) { rule in
                    RuleChip(label: rule.summaryText)
                }
            }
            .martianRowSurface()
            .martianStandardListRow(artworkSize: 0)
        }
    }

    private var emptyPlaylistRow: some View {
        Text("No items yet.")
            .font(MartianTheme.Typography.rowMeta)
            .foregroundColor(MartianTheme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 18)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private var emptySmartPlaylistRow: some View {
        Text("No matching episodes.")
            .font(MartianTheme.Typography.rowMeta)
            .foregroundColor(MartianTheme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 18)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func playlistItemRow(_ item: PlaylistItem, duration: TimeInterval?) -> some View {
        PlaylistMediaRow(
            item: item, duration: duration, podcastViewModel: podcastViewModel,
            playerViewModel: playerViewModel,
            isPreparing: isPreparing && preparingID == item.objectID,
            onDetails: { episode, podcast in
                selectedItem = item
                if let episode { selectedEpisode = episode }
                else { selectedPodcast = podcast }
            },
            onPlay: { play(item) },
            onAddToPlaylist: { viewModel.addSource = .episode($0) },
            onRemove: { viewModel.remove(item) }
        )
        .martianStandardListRow()
        .swipeActions {
            Button("Remove", systemImage: "minus.circle", role: .destructive) { viewModel.remove(item) }
        }
    }

    private func smartEpisodeRow(_ episode: Episode) -> some View {
        PlaylistMediaRow(
            episode: episode, podcastViewModel: podcastViewModel,
            playerViewModel: playerViewModel,
            isPreparing: isPreparing && preparingID == episode.objectID,
            showsNewBadge: !(playlist.smartDefinition?.suppressesNewBadge ?? false),
            onDetails: { episode, _ in selectedItem = nil; selectedEpisode = episode },
            onPlay: { play(episode) },
            onAddToPlaylist: { viewModel.addSource = .episode($0) }
        )
        .episodeRowActions(episode: episode, provider: podcastViewModel)
        .martianStandardListRow()
    }

    private var playlistMenu: some View {
        Menu {
            Button { viewModel.playlistToRename = playlist } label: {
                Label("Rename", systemImage: "pencil")
            }
            if playlist.isSmartPlaylist {
                Button { viewModel.smartPlaylistToEdit = playlist } label: {
                    Label("Edit Rules", systemImage: "slider.horizontal.3")
                }
            }
            Button {
                viewModel.setSyncToWatch(!playlist.syncToWatch, for: playlist)
            } label: {
                Label(
                    playlist.syncToWatch ? "Stop Syncing to Watch" : "Sync to Watch",
                    systemImage: playlist.syncToWatch ? "applewatch.slash" : "applewatch"
                )
            }
            PinePodsSkipAdsPlaylistMenuItem(playlist: playlist)
            Button {
                playFromBeginning()
            } label: {
                Label("Play from Beginning", systemImage: "backward.end")
            }
            Button(role: .destructive) {
                viewModel.delete(playlist)
                dismiss()
            } label: {
                Label("Delete", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Playlist actions")
    }

    private var header: some View {
        HStack(spacing: MartianTheme.Layout.listRowHStackSpacing) {
            PlaylistArtworkView(playlist: playlist, size: 82, preparedPodcasts: detail?.artworkPodcasts ?? [])
            VStack(alignment: .leading, spacing: 4) {
                Text(detailSummary)
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                if let summary = playlist.smartSortSummary {
                    Text(summary)
                        .font(MartianTheme.Typography.rowMeta)
                        .foregroundColor(MartianTheme.textSecondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets())
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(MartianTheme.separator)
                .frame(height: 0.5)
        }
    }

    private var actionButtonsRow: some View {
        Group {
            if detail?.hasContent == false {
                Button {
                    if playlist.isSmartPlaylist {
                        viewModel.smartPlaylistToEdit = playlist
                    } else {
                        showAddContent()
                    }
                } label: {
                    Label(playlist.isSmartPlaylist ? "Edit Rules" : "Add Content", systemImage: playlist.isSmartPlaylist ? "slider.horizontal.3" : "plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.martianPrimary)
            } else {
                HStack(spacing: 10) {
                    Button {
                        playCurrentPosition()
                    } label: {
                        Label(isPreparing ? "Preparing…" : "Play", systemImage: "play.fill")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.martianPrimary)
                    .disabled(isPreparing)

                    if playlist.isSmartPlaylist {
                        Button {
                            viewModel.smartPlaylistToEdit = playlist
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.body.weight(.semibold))
                                .frame(width: 52, height: 44)
                        }
                        .buttonStyle(.bordered)
                        .tint(MartianTheme.textSecondary)
                        .accessibilityLabel("Edit Rules")
                    } else {
                        Button {
                            showAddContent()
                        } label: {
                            Label("Add Content", systemImage: "plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets())
    }

    private func performPlayback(for id: NSManagedObjectID? = nil, _ action: @escaping @MainActor () async -> Bool) {
        guard !isPreparing, !playerViewModel.isLoading else { return }
        isPreparing = true
        preparingID = id
        Task { @MainActor in
            defer { isPreparing = false; preparingID = nil }
            if await action() { presentationViewModel.presentFullScreenPlayer() }
        }
    }

    private func play(_ item: PlaylistItem) {
        performPlayback(for: item.objectID) { await playerViewModel.playPlaylist(playlist, startingAt: item) }
    }

    private func play(_ episode: Episode) {
        performPlayback(for: episode.objectID) { await playerViewModel.playPlaylist(playlist, startingAt: episode) }
    }

    private func playCurrentPosition() {
        performPlayback { await playerViewModel.playPlaylist(playlist) }
    }

    private func playFromBeginning() {
        performPlayback { await playerViewModel.playPlaylist(playlist, fromBeginning: true) }
    }

    private func showAddContent() {
        viewModel.addItemsTarget = PlaylistAddItemsTarget(playlist: playlist)
    }

    /// Count and duration come from the snapshot; until it lands, the list row's snapshot
    /// (already built for the library screen) fills in.
    private var detailSummary: String {
        let count: Int
        let duration: TimeInterval?
        if let snapshot = detail?.snapshot {
            (count, duration) = (snapshot.itemCount, snapshot.knownDuration)
        } else if let row = viewModel.rowSnapshots[playlist.objectID] {
            (count, duration) = (row.itemCount, row.knownDuration)
        } else {
            return "Loading…"
        }
        let countText = "\(count) \(count == 1 ? "item" : "items")"
        if let duration {
            return "\(countText) · \(PlaylistFormatting.duration(duration))"
        }
        return "\(countText) · -"
    }


}

private enum PlaylistFormatting {
    static func duration(_ duration: TimeInterval) -> String {
        guard duration.isFinite, duration > 0 else { return "0 min" }
        let minutes = Int(duration / 60)
        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        if hours > 0 {
            return "\(hours)h \(remainingMinutes)m"
        }
        return "\(max(1, remainingMinutes)) min"
    }
}

/// Left-to-right wrapping layout for variable-width chips.
private struct RuleChipFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (index, origin) in result.origins.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowHeight), origins)
    }
}

/// Shared manual/smart playlist row. Relationship metadata is captured on change;
/// the retained objects are used only by explicit actions.
private struct PlaylistMediaRow: View {
    var item: PlaylistItem? = nil
    var episode: Episode? = nil
    var duration: TimeInterval? = nil
    /// Used only by actions; not observed, so view-model publishes don't re-render every row.
    let podcastViewModel: PodcastViewModel
    var playerViewModel: PlayerViewModel? = nil
    let isPreparing: Bool
    var showsNewBadge = true
    let onDetails: (Episode?, Podcast?) -> Void
    let onPlay: () -> Void
    let onAddToPlaylist: (Episode) -> Void
    var onRemove: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.appAccent) private var appAccent
    @State private var snapshot = EpisodePresentationSnapshot()
    @State private var title = "Loading…"
    @State private var subtitle = ""
    @State private var resolvedEpisode: Episode?
    @State private var resolvedPodcast: Podcast?
    @State private var relatedIDs: Set<NSManagedObjectID> = []
    /// True while the episode's download row still has a temporary id (see `EpisodePresentationSnapshot.isAffected`).
    @State private var downloadRowIsUnsettled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: MartianTheme.Layout.rowContentSpacing) {
                // Artwork and text are one control: the whole row opens Details.
                Button(action: showDetails) {
                    HStack(alignment: .center, spacing: MartianTheme.Layout.rowContentSpacing) {
                        artwork
                        VStack(alignment: .leading, spacing: 4) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title)
                                    .font(MartianTheme.Typography.listRowTitle)
                                    .foregroundStyle(MartianTheme.textPrimary)
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                metadataLine
                            }
                            .multilineTextAlignment(.leading)
                            if resolvedEpisode != nil {
                                EpisodeDownloadFailureLine(episodeId: snapshot.id, persisted: snapshot.download)
                            }
                            if resolvedEpisode != nil, !snapshot.isPlayed, snapshot.currentTime > 0 {
                                ProgressView(value: snapshot.progress).tint(appAccent)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel([title, subtitle].filter { !$0.isEmpty }.joined(separator: ", "))
                .accessibilityHint("Opens details")
                if dynamicTypeSize.isAccessibilitySize {
                    Menu {
                        menuItems
                    } label: {
                        Image(systemName: "ellipsis")
                            .foregroundStyle(MartianTheme.textSecondary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("More options for \(title)")
                } else if let playerViewModel {
                    NowPlayingRowMarker(playerViewModel: playerViewModel, playableId: snapshot.id)
                }
            }
            if FeatureFlags.watchSyncEnabled, let sync = snapshot.syncState,
               sync.shouldSync || sync.state?.lowercased() == "removed" {
                EpisodeWatchSyncChip(syncState: sync) {
                    WatchSyncCoordinator.shared.resetEpisodeSyncState(for: $0)
                }
            }
        }
        .martianRowSurface()
        .contextMenu { menuItems }
        .accessibilityActions { menuItems }
        .onAppear(perform: refresh)
        .onReceive(ManagedObjectChangeFeed.shared.publisher) { change in
            if change.touches(relatedIDs) || downloadRowIsUnsettled { refresh() }
        }
    }

    private var artwork: some View {
        PodcastArtworkThumbnail(
            cacheKey: snapshot.artworkCacheKey, artworkData: snapshot.artworkData,
            artworkURL: snapshot.artworkURL, episodeArtworkURL: snapshot.episodeArtworkURL,
            size: MartianTheme.Layout.rowArtworkSize, cornerRadius: MartianTheme.Layout.rowArtworkCornerRadius,
            showsFavoriteBadge: snapshot.isFavorite
        )
        .martianPlayedArtwork(snapshot.isPlayed)
    }

    @ViewBuilder private var menuItems: some View {
        if let playerViewModel, resolvedEpisode != nil {
            RowPlayMenuButton(playerViewModel: playerViewModel, playableId: snapshot.id,
                              hasProgress: snapshot.currentTime > 0, onPlay: onPlay)
                .disabled(isPreparing)
        }
        Button("Details", systemImage: "info.circle", action: showDetails)
        if let episode = resolvedEpisode {
            Button("Add to Playlist", systemImage: "text.badge.plus") { onAddToPlaylist(episode) }
            Button(snapshot.isPlayed ? "Mark Unplayed" : "Mark Played", systemImage: "checkmark.circle") { togglePlayed() }
            Button(snapshot.isFavorite ? "Unfavorite Episode" : "Favorite Episode", systemImage: "star") {
                podcastViewModel.toggleFavorite(episode)
            }
            EpisodeDownloadMenuItems(episode: episode, persisted: snapshot.download)
        }
        if let onRemove {
            Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive, action: onRemove)
        }
    }

    private func togglePlayed() {
        guard let episode = resolvedEpisode else { return }
        if episode.isPlayed { podcastViewModel.markAsUnplayed(episode) }
        else { podcastViewModel.markAsPlayed(episode) }
    }

    /// One truncating line: a leading "New" dot, the subtitle, then compact status icons.
    private var metadataLine: some View {
        HStack(spacing: 5) {
            if resolvedEpisode != nil, showsNewBadge, snapshot.isNew, !snapshot.isPlayed, snapshot.currentTime <= 0 {
                Circle().fill(appAccent).frame(width: 7, height: 7)
                    .accessibilityLabel("New")
            }
            Text(subtitle)
                .font(MartianTheme.Typography.listRowMeta)
                .foregroundStyle(MartianTheme.textSecondary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.tail)
            if resolvedEpisode != nil {
                if snapshot.isPlayed {
                    Image(systemName: "checkmark.circle").font(.caption)
                        .foregroundStyle(MartianTheme.textSecondary).accessibilityLabel("Played")
                }
                EpisodeDownloadGlyph(episodeId: snapshot.id, persisted: snapshot.download)
            }
        }
    }

    private func showDetails() { onDetails(resolvedEpisode, resolvedPodcast) }

    private func refresh() {
        guard item?.isDeleted != true, episode?.isDeleted != true else { return }
        resolvedEpisode = episode ?? item?.episode
        resolvedPodcast = item?.podcast ?? resolvedEpisode?.podcast
        relatedIDs = Set([item?.objectID, resolvedEpisode?.objectID, resolvedPodcast?.objectID,
                          resolvedEpisode?.watchSyncState?.objectID,
                          resolvedEpisode?.download?.objectID].compactMap { $0 })
        downloadRowIsUnsettled = resolvedEpisode?.download?.objectID.isTemporaryID == true
        if let episode = resolvedEpisode {
            snapshot = .capture(episode)
            title = snapshot.title
            var parts = [snapshot.podcastTitle]
            if let date = snapshot.pubDate { parts.append(date.formatted(date: .abbreviated, time: .omitted)) }
            if snapshot.duration.isFinite && snapshot.duration > 0 {
                parts.append(PlaylistFormatting.duration(snapshot.duration))
            }
            subtitle = parts.joined(separator: " · ")
        } else {
            title = item?.displayTitle ?? "Unavailable Item"
            subtitle = item?.displaySubtitle ?? ""
            if let duration { subtitle += " · \(PlaylistFormatting.duration(duration))" }
            snapshot = EpisodePresentationSnapshot()
            snapshot.artworkData = resolvedPodcast?.artworkData
            snapshot.artworkURL = resolvedPodcast?.artworkURL
            snapshot.artworkCacheKey = resolvedPodcast?.id?.uuidString ?? "playlist-item"
            snapshot.isFavorite = resolvedPodcast?.isFavorite ?? false
        }
    }
}
