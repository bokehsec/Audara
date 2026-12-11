//
//  AdaptiveNavigationModel.swift
//  Audara
//
//  Navigation state shared by the compact tab layout and the wide iPad split layout.
//  Lives above the layout switch so resizing or rotating keeps the destination and the
//  selected book or show. Holds IDs and scalars only, never managed objects.
//

import SwiftUI

/// Which root layout fits the current window.
enum AdaptiveLayoutMode: Equatable {
    /// iPhone and narrow iPad windows: the existing tab bar, pushes, sheets and full-screen player.
    case compact
    /// Wide iPad windows: sidebar, list beside detail, Now Playing in the detail area.
    case wide

    /// Width needed for a sidebar destination to show its list beside a readable detail.
    static let minimumWideWidth: CGFloat = 700
    /// Accessibility text sizes need more room before a list and its detail fit side by side.
    static let minimumWideWidthAccessibility: CGFloat = 1_100

    /// Wide only on iPad, in a regular-width window that is wide enough at the current text
    /// size. Split View, Slide Over and narrow Stage Manager windows fall back to compact.
    static func resolve(
        isPad: Bool,
        horizontalSizeClass: UserInterfaceSizeClass?,
        windowWidth: CGFloat,
        dynamicTypeSize: DynamicTypeSize
    ) -> AdaptiveLayoutMode {
        guard isPad, horizontalSizeClass == .regular, windowWidth.isFinite else { return .compact }
        let minimum = dynamicTypeSize.isAccessibilitySize ? minimumWideWidthAccessibility : minimumWideWidth
        return windowWidth >= minimum ? .wide : .compact
    }
}

/// A sidebar row: the five main destinations plus Settings.
enum SidebarDestination: Hashable, CaseIterable, Identifiable {
    case home, audiobooks, podcasts, playlists, discover, settings

    var id: Self { self }

    init(tab: MainTab) {
        switch tab {
        case .home: self = .home
        case .library: self = .audiobooks
        case .podcasts: self = .podcasts
        case .playlists: self = .playlists
        case .discover: self = .discover
        }
    }

    /// The tab that shows this destination in the compact layout. Settings lives under Home there.
    var tab: MainTab {
        switch self {
        case .home, .settings: return .home
        case .audiobooks: return .library
        case .podcasts: return .podcasts
        case .playlists: return .playlists
        case .discover: return .discover
        }
    }

    var title: String {
        switch self {
        case .home: return "Home"
        case .audiobooks: return "Audiobooks"
        case .podcasts: return "Podcasts"
        case .playlists: return "Playlists"
        case .discover: return "Discover"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        self == .settings ? "gearshape" : tab.icon
    }

    var accessibilityIdentifier: String { "sidebar.\(String(describing: self))" }

    /// Destinations that show a list beside the selected item's details on wide windows.
    var hasListDetail: Bool { self == .audiobooks || self == .podcasts }
}

@MainActor
@Observable
final class AdaptiveNavigationModel {
    /// The tab shown by the compact layout and the matching sidebar row on wide windows.
    var destination: MainTab = .home
    /// Settings has a sidebar row on wide windows; compact keeps it under Home.
    var isSettingsSelected = false
    var selectedAudiobookID: UUID?
    var selectedPodcastID: UUID?

    /// Sidebar selection on wide windows. Choosing a main destination leaves Settings.
    var sidebarSelection: SidebarDestination {
        get { isSettingsSelected ? .settings : SidebarDestination(tab: destination) }
        set {
            isSettingsSelected = newValue == .settings
            if newValue != .settings { destination = newValue.tab }
        }
    }

    /// Selection for the compact tab bar. Picking a tab there also leaves Settings.
    var compactTab: MainTab {
        get { destination }
        set {
            destination = newValue
            isSettingsSelected = false
        }
    }

    func selectAudiobook(_ id: UUID?) { selectedAudiobookID = id }
    func selectPodcast(_ id: UUID?) { selectedPodcastID = id }

    /// Clears the book selection when the book was deleted or filtered out of the list.
    func resolveAudiobookSelection(availableIDs: [UUID]) {
        selectedAudiobookID = Self.resolvedSelection(selectedAudiobookID, availableIDs: availableIDs)
    }

    /// Clears the show selection when the show was unsubscribed.
    func resolvePodcastSelection(availableIDs: [UUID]) {
        selectedPodcastID = Self.resolvedSelection(selectedPodcastID, availableIDs: availableIDs)
    }

    nonisolated static func resolvedSelection(_ selection: UUID?, availableIDs: [UUID]) -> UUID? {
        guard let selection, availableIDs.contains(selection) else { return nil }
        return selection
    }
}

/// Where each playback surface appears, so exactly one set of controls is reachable at a time.
struct PlaybackChromeLayout: Equatable {
    /// The compact dock (mini player).
    var showsDock: Bool
    /// Now Playing inside the wide layout's detail area.
    var showsPlayerInDetail: Bool
    /// The existing full-screen player over everything (compact layout).
    var showsFullScreenPlayer: Bool

    static func resolve(
        layout: AdaptiveLayoutMode,
        hasCurrentItem: Bool,
        presentationState: PlayerPresentationState
    ) -> PlaybackChromeLayout {
        let expanded = presentationState == .expanded
        let dock = hasCurrentItem && presentationState == .mini
        switch layout {
        case .compact:
            return PlaybackChromeLayout(showsDock: dock, showsPlayerInDetail: false, showsFullScreenPlayer: expanded)
        case .wide:
            return PlaybackChromeLayout(showsDock: dock, showsPlayerInDetail: expanded, showsFullScreenPlayer: false)
        }
    }
}

/// Lets library rows open details in the wide layout's detail column instead of their
/// compact sheet or push. Absent (the default) on iPhone and narrow windows.
struct LibraryDetailRouter {
    var selectedAudiobookID: UUID?
    var selectedPodcastID: UUID?
    var showAudiobook: (UUID) -> Void
    var showPodcast: (UUID) -> Void
}

private struct LibraryDetailRouterKey: EnvironmentKey {
    static let defaultValue: LibraryDetailRouter? = nil
}

private struct AdaptiveLayoutModeKey: EnvironmentKey {
    static let defaultValue: AdaptiveLayoutMode = .compact
}

extension EnvironmentValues {
    var libraryDetailRouter: LibraryDetailRouter? {
        get { self[LibraryDetailRouterKey.self] }
        set { self[LibraryDetailRouterKey.self] = newValue }
    }

    var adaptiveLayoutMode: AdaptiveLayoutMode {
        get { self[AdaptiveLayoutModeKey.self] }
        set { self[AdaptiveLayoutModeKey.self] = newValue }
    }
}

/// Home places Continue Listening beside On Deck only when both columns stay readable
/// at the current text size, and only in the wide iPad layout.
enum HomeColumnLayout {
    static let minimumColumnWidth: CGFloat = 340
    static let minimumColumnWidthAccessibility: CGFloat = 560
    static let columnSpacing: CGFloat = 24
    /// Widest Home grows to when it shows two columns.
    static let twoColumnMaximumWidth: CGFloat = 1_240

    static func usesTwoColumns(
        layout: AdaptiveLayoutMode,
        availableWidth: CGFloat,
        dynamicTypeSize: DynamicTypeSize,
        hasContinueListening: Bool,
        hasOnDeck: Bool
    ) -> Bool {
        guard layout == .wide, hasContinueListening, hasOnDeck, availableWidth.isFinite else { return false }
        let column = dynamicTypeSize.isAccessibilitySize ? minimumColumnWidthAccessibility : minimumColumnWidth
        return availableWidth >= column * 2 + columnSpacing
    }
}
