//
//  PinePodsSettingsView.swift
//  Audara
//
//  PP-1: link Audara to a PinePods server so play position and played state stay in sync.
//

import SwiftUI

struct PinePodsSettingsView: View {
    @StateObject private var viewModel = PinePodsSettingsViewModel()
    @Environment(\.appAccent) private var appAccent
    @FocusState private var focusedField: Field?
    @State private var confirmingDisconnect = false

    private enum Field { case server, key }

    var body: some View {
        List {
            if let account = viewModel.account {
                if viewModel.needsAttention { attentionSection }
                connectedSection(account)
                syncSection
                skipAdsSection
                if viewModel.needsAttention { formSection(title: "Reconnect") }
            } else {
                formSection(title: "Server")
            }
            if let message = viewModel.errorMessage {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(MartianTheme.Typography.rowSubtitle)
                        .foregroundColor(MartianTheme.statusWarning)
                        .martianListRow()
                }
            }
        }
        .navigationTitle("PinePods")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
        .task { viewModel.refresh() }
        .alert("Start with On Deck?", isPresented: $viewModel.offerOnDeckStart) {
            Button("Yes") { viewModel.startWithOnDeck(true) }
            Button("No", role: .cancel) { viewModel.startWithOnDeck(false) }
        } message: {
            Text("Audara can check the episodes coming up in On Deck first. You can add other playlists and shows any time.")
        }
        .confirmationDialog("Disconnect from PinePods?", isPresented: $confirmingDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { viewModel.disconnect() }
        } message: {
            Text("Your podcasts, downloads and playlists stay exactly as they are. Audara just stops syncing play position with PinePods.")
        }
    }

    private var attentionSection: some View {
        Section {
            Label("PinePods stopped accepting this key. Reconnect with a new key to resume syncing. Changes you make in the meantime are kept and sent afterwards.",
                  systemImage: "exclamationmark.triangle.fill")
                .font(MartianTheme.Typography.rowSubtitle)
                .foregroundColor(MartianTheme.statusWarning)
                .martianListRow()
        }
    }

    private func formSection(title: String) -> some View {
        Section(
            header: Text(title).foregroundColor(MartianTheme.textSecondary),
            footer: Text("Create an API key in PinePods › Settings › API Keys. Audara keeps it on this device only.")
                .foregroundColor(MartianTheme.textSecondary)
        ) {
            TextField("Server address", text: $viewModel.serverAddress, prompt: Text("http://pinepods.local:8040"))
                .textContentType(.URL)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .foregroundColor(MartianTheme.textPrimary)
                .focused($focusedField, equals: .server)
                .submitLabel(.next)
                .onSubmit { focusedField = .key }
                .martianListRow()

            SecureField("API key", text: $viewModel.apiKey)
                // Not a password: without a content type iOS offers to save it to Passwords on leaving.
                .textContentType(.oneTimeCode)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .foregroundColor(MartianTheme.textPrimary)
                .focused($focusedField, equals: .key)
                .submitLabel(.go)
                .onSubmit { Task { await viewModel.connect() } }
                .martianListRow()

            Button {
                focusedField = nil
                Task { await viewModel.connect() }
            } label: {
                HStack {
                    if viewModel.isBusy {
                        ProgressView().controlSize(.small)
                        Text("Connecting…")
                    } else {
                        Text("Connect")
                    }
                    Spacer()
                }
                .foregroundColor(viewModel.canConnect ? appAccent : MartianTheme.textSecondary)
            }
            .disabled(!viewModel.canConnect)
            .martianListRow()
        }
    }

    private func connectedSection(_ account: PinePodsAccount) -> some View {
        Section(
            header: Text("Connected").foregroundColor(MartianTheme.textSecondary),
            footer: Text("Audara keeps its own podcasts and downloads. Shows are matched to PinePods by their feed address.")
                .foregroundColor(MartianTheme.textSecondary)
        ) {
            LabeledContent("Server", value: account.serverURL)
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()
            LabeledContent("Shows", value: PinePodsSettingsViewModel.showsText(
                matched: viewModel.status.matchedShows, total: viewModel.status.remoteShows))
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()
            Button("Disconnect", role: .destructive) { confirmingDisconnect = true }
                .martianListRow()
        }
    }

    private var skipAdsSection: some View {
        Section(
            header: Text("Skip Ads").foregroundColor(MartianTheme.textSecondary),
            footer: Text(viewModel.adRemovalReady
                ? "Audara downloads covered episodes from your PinePods server, which marks the ads, and jumps over them while you listen. Works for downloaded episodes. Each episode takes your server a few minutes to check."
                : "")
                .foregroundColor(MartianTheme.textSecondary)
        ) {
            if !viewModel.adRemovalReady {
                Text("Ad skipping needs the AI add-on on your PinePods server, and it isn't ready yet. Turn it on in PinePods, then come back here.")
                    .font(MartianTheme.Typography.rowSubtitle)
                    .foregroundColor(MartianTheme.textSecondary)
                    .martianListRow()
            } else {
                Toggle(isOn: Binding(
                    get: { viewModel.skipAdsOn },
                    set: { viewModel.setSkipAdsOn($0) }
                )) {
                    Text("Skip Ads").foregroundColor(MartianTheme.textPrimary)
                }
                .tint(appAccent)
                .martianListRow()

                if viewModel.skipAdsOn {
                    NavigationLink {
                        PinePodsSkipAdsPlaylistsView(viewModel: viewModel)
                    } label: {
                        valueRow("Playlists", viewModel.playlistsValueText)
                    }
                    .martianListRow()

                    NavigationLink {
                        PinePodsSkipAdsShowsView(viewModel: viewModel)
                    } label: {
                        valueRow("Shows", viewModel.showsValueText)
                    }
                    .martianListRow()

                    HStack {
                        Text("Episodes per playlist").foregroundColor(MartianTheme.textPrimary)
                        Spacer()
                        Picker("Episodes per playlist", selection: Binding(
                            get: { viewModel.episodesPerPlaylist },
                            set: { viewModel.setEpisodesPerPlaylist($0) }
                        )) {
                            ForEach(PinePodsAdSkipCoordinator.playlistLimitChoices, id: \.self) { Text("\($0)").tag($0) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .tint(MartianTheme.textSecondary)
                    }
                    .martianListRow()

                    LabeledContent("Status", value: viewModel.coverage.summary)
                        .foregroundColor(MartianTheme.textPrimary)
                        .martianListRow()
                }
            }
        }
    }

    private func valueRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundColor(MartianTheme.textPrimary)
            Spacer()
            Text(value)
                .foregroundColor(MartianTheme.textSecondary)
                .lineLimit(1)
        }
    }

    private var syncSection: some View {
        Section(
            header: Text("Listening Progress").foregroundColor(MartianTheme.textSecondary),
            footer: Text("Where you are in an episode, and whether you've finished it, is shared both ways whenever your phone can reach the server.")
                .foregroundColor(MartianTheme.textSecondary)
        ) {
            LabeledContent("Last synced", value: PinePodsSettingsViewModel.lastSyncText(viewModel.status.lastSyncAt))
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()
            LabeledContent("Waiting to send", value: viewModel.status.pendingChanges == 0
                ? "Nothing" : "\(viewModel.status.pendingChanges) change\(viewModel.status.pendingChanges == 1 ? "" : "s")")
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()
            Button {
                Task { await viewModel.syncNow() }
            } label: {
                HStack {
                    if viewModel.status.isSyncing { ProgressView().controlSize(.small) }
                    Text(viewModel.status.isSyncing ? "Syncing…" : "Sync Now")
                    Spacer()
                }
                .foregroundColor(appAccent)
            }
            .disabled(viewModel.status.isSyncing)
            .martianListRow()
        }
    }
}

/// "Skip Ads" for one show, in the show's "..." menu. Appears only when the PinePods account is
/// connected, the show is matched and the server's AI add-on is ready.
struct PinePodsSkipAdsMenuItem: View {
    let podcast: Podcast
    @ObservedObject private var coordinator = PinePodsAdSkipCoordinator.shared

    var body: some View {
        if coordinator.isAvailable(for: podcast) {
            let enabled = coordinator.isEnabled(for: podcast)
            Button {
                coordinator.setSkipAds(!enabled, for: podcast)
            } label: {
                Label(enabled ? "Stop Skipping Ads" : "Skip Ads", systemImage: enabled ? "forward.end.fill" : "forward.end")
            }
        }
    }
}

/// Playlists Skip Ads covers: remove from the list, or add from every playlist.
struct PinePodsSkipAdsPlaylistsView: View {
    @ObservedObject var viewModel: PinePodsSettingsViewModel

    var body: some View {
        List {
            Section(
                footer: Text("Audara checks the first \(viewModel.episodesPerPlaylist) unplayed episodes of each playlist, in the order the playlist shows them.")
                    .foregroundColor(MartianTheme.textSecondary)
            ) {
                if viewModel.chosenPlaylists.isEmpty {
                    Text("No playlists yet.")
                        .font(MartianTheme.Typography.rowSubtitle)
                        .foregroundColor(MartianTheme.textSecondary)
                        .martianListRow()
                }
                ForEach(viewModel.chosenPlaylists) { playlist in
                    Text(playlist.title)
                        .foregroundColor(MartianTheme.textPrimary)
                        .martianListRow()
                        .swipeActions {
                            Button("Remove", role: .destructive) { viewModel.setPlaylist(playlist.id, chosen: false) }
                        }
                }
                NavigationLink {
                    PinePodsSkipAdsPlaylistPicker(viewModel: viewModel)
                } label: {
                    Label("Add Playlist…", systemImage: "plus")
                        .foregroundColor(MartianTheme.textPrimary)
                }
                .martianListRow()
            }
        }
        .navigationTitle("Playlists")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
    }
}

/// Every playlist, built-in first; a check mark shows the ones Skip Ads covers.
struct PinePodsSkipAdsPlaylistPicker: View {
    @ObservedObject var viewModel: PinePodsSettingsViewModel
    @Environment(\.appAccent) private var appAccent

    var body: some View {
        List {
            let builtIn = viewModel.allPlaylists.filter(\.isBuiltIn)
            let others = viewModel.allPlaylists.filter { !$0.isBuiltIn }
            if !builtIn.isEmpty {
                Section(header: Text("Built-in").foregroundColor(MartianTheme.textSecondary)) {
                    ForEach(builtIn) { row($0) }
                }
            }
            if !others.isEmpty {
                Section(header: Text("Your Playlists").foregroundColor(MartianTheme.textSecondary)) {
                    ForEach(others) { row($0) }
                }
            }
        }
        .navigationTitle("Add Playlist")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
        .task { viewModel.loadAllPlaylists() }
    }

    private func row(_ playlist: PinePodsPlaylistChoice) -> some View {
        let chosen = viewModel.chosenPlaylists.contains { $0.id == playlist.id }
        return Button {
            viewModel.setPlaylist(playlist.id, chosen: !chosen)
        } label: {
            HStack {
                Text(playlist.title).foregroundColor(MartianTheme.textPrimary)
                Spacer()
                if chosen { Image(systemName: "checkmark").foregroundColor(appAccent) }
            }
        }
        .martianListRow()
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Shows whose every new episode is covered: remove from the list, or add a matched show.
struct PinePodsSkipAdsShowsView: View {
    @ObservedObject var viewModel: PinePodsSettingsViewModel

    var body: some View {
        List {
            Section(
                footer: Text("Every new episode of these shows is checked, wherever it is in your library.")
                    .foregroundColor(MartianTheme.textSecondary)
            ) {
                if viewModel.enabledAdShows.isEmpty {
                    Text("No shows yet.")
                        .font(MartianTheme.Typography.rowSubtitle)
                        .foregroundColor(MartianTheme.textSecondary)
                        .martianListRow()
                }
                ForEach(viewModel.enabledAdShows) { show in
                    Text(show.title)
                        .foregroundColor(MartianTheme.textPrimary)
                        .martianListRow()
                        .swipeActions {
                            Button("Remove", role: .destructive) { viewModel.setSkipAds(false, for: show) }
                        }
                }
                NavigationLink {
                    PinePodsSkipAdsShowPicker(viewModel: viewModel)
                } label: {
                    Label("Add Show…", systemImage: "plus")
                        .foregroundColor(MartianTheme.textPrimary)
                }
                .martianListRow()
            }
        }
        .navigationTitle("Shows")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
    }
}

/// Matched shows that are not on yet.
struct PinePodsSkipAdsShowPicker: View {
    @ObservedObject var viewModel: PinePodsSettingsViewModel
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let shows = viewModel.addableAdShows(matching: search)
        List {
            if shows.isEmpty {
                Text(search.isEmpty ? "Every matched show is already on." : "No matching shows.")
                    .font(MartianTheme.Typography.rowSubtitle)
                    .foregroundColor(MartianTheme.textSecondary)
                    .martianListRow()
            }
            ForEach(shows) { show in
                Button {
                    viewModel.setSkipAds(true, for: show)
                    dismiss()
                } label: {
                    HStack {
                        Text(show.title).foregroundColor(MartianTheme.textPrimary)
                        Spacer()
                    }
                }
                .martianListRow()
            }
        }
        .navigationTitle("Add Show")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find a show")
    }
}

/// "Skip Ads" for one playlist, in the playlist's "..." menu. Appears only when the PinePods
/// account is connected and the server's AI add-on is ready.
struct PinePodsSkipAdsPlaylistMenuItem: View {
    let playlist: Playlist

    var body: some View {
        if PinePodsAccountStore.shared.isConnected { Inner(playlist: playlist) }
    }

    private struct Inner: View {
        let playlist: Playlist
        @ObservedObject private var coordinator = PinePodsAdSkipCoordinator.shared

        var body: some View {
            if coordinator.canChoosePlaylists {
                let enabled = coordinator.isSkippingAds(in: playlist)
                Button {
                    coordinator.setSkipAds(!enabled, in: playlist)
                } label: {
                    Label(enabled ? "Stop Skipping Ads" : "Skip Ads", systemImage: enabled ? "forward.end.fill" : "forward.end")
                }
            }
        }
    }
}

/// Quiet marker under a playlist's name in the playlist list while Skip Ads covers it.
struct PinePodsSkipAdsPlaylistIndicator: View {
    let playlist: Playlist

    var body: some View {
        if PinePodsAccountStore.shared.isConnected { Inner(playlist: playlist) }
    }

    private struct Inner: View {
        let playlist: Playlist
        @ObservedObject private var coordinator = PinePodsAdSkipCoordinator.shared

        var body: some View {
            if coordinator.isSkippingAds(in: playlist) {
                HStack(spacing: 4) {
                    Image(systemName: "forward.end.fill").font(.caption2.weight(.semibold))
                    Text("Skipping ads").font(MartianTheme.Typography.rowMeta)
                }
                .foregroundColor(MartianTheme.textSecondary)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Skipping ads")
            }
        }
    }
}
