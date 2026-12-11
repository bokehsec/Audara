//
//  WideSplitLayout.swift
//  Audara
//
//  Wide iPad windows: a sidebar of destinations beside the selected destination.
//  The playback dock sits at the bottom of the detail column so the sidebar stays clear.
//

import SwiftUI

struct WideSplitLayout<Detail: View, Dock: View, Player: View>: View {
    @Bindable var navigation: AdaptiveNavigationModel
    let showsDock: Bool
    /// Now Playing in the detail area. Audiobooks and Podcasts place it beside their list
    /// themselves; other destinations show it across the detail column.
    let showsPlayerInDetail: Bool
    @ViewBuilder let detail: (SidebarDestination) -> Detail
    @ViewBuilder let dock: () -> Dock
    @ViewBuilder let player: () -> Player

    @Environment(\.appAccent) private var appAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var mainDestinations: [SidebarDestination] {
        SidebarDestination.allCases.filter { destination in
            switch destination {
            case .podcasts, .discover: return FeatureFlags.podcastsEnabled
            case .playlists: return FeatureFlags.playlistsEnabled
            case .settings: return false
            case .home, .audiobooks: return true
            }
        }
    }

    private var sidebarSelection: Binding<SidebarDestination?> {
        Binding(
            get: { navigation.sidebarSelection },
            set: { if let newValue = $0 { navigation.sidebarSelection = newValue } }
        )
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: sidebarSelection) {
                Section {
                    ForEach(mainDestinations) { destination in
                        sidebarRow(destination)
                    }
                }
                Section {
                    sidebarRow(.settings)
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("Audara")
            .navigationSplitViewColumnWidth(240)
            // The sidebar stays visible on wide windows: destination views draw their own
            // headers and hide the detail navigation bar, which would also hide a toggle.
            .toolbar(removing: .sidebarToggle)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("sidebar")
        } detail: {
            ZStack {
                detail(navigation.sidebarSelection)
                    // Each destination keeps its own navigation stack, as each tab does in compact.
                    .id(navigation.sidebarSelection)
                    // Kept alive under Now Playing so closing it returns to the same place.
                    .allowsHitTesting(!playerCoversDetail)
                    .accessibilityHidden(playerCoversDetail)
                if playerCoversDetail {
                    player()
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("pane.nowPlaying")
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                        .zIndex(1)
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.9), value: playerCoversDetail)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                    if showsDock {
                        dock()
                            .martianReadableContent(maximumWidth: 680)
                            .padding(.bottom, 8)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("wide.dock")
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.9), value: showsDock)
        }
        .navigationSplitViewStyle(.balanced)
        .tint(appAccent)
    }

    private var playerCoversDetail: Bool {
        showsPlayerInDetail && !navigation.sidebarSelection.hasListDetail
    }

    private func sidebarRow(_ destination: SidebarDestination) -> some View {
        Label(destination.title, systemImage: destination.systemImage)
            // The sidebar keeps a fixed width; large text shrinks a label rather than
            // breaking it mid-word.
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .tag(destination)
            .accessibilityIdentifier(destination.accessibilityIdentifier)
    }
}
