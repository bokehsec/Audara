//
//  WideLibraryPanes.swift
//  Audara
//
//  Wide iPad layout for Audiobooks and Podcasts: the existing library list stays visible
//  beside the selected book or show. Rows route through stable IDs held by
//  AdaptiveNavigationModel; managed objects are resolved here from the loaded lists.
//

import SwiftUI
import CoreData

// MARK: - List beside detail

/// A library list with the selected item's details beside it. Narrower panes (large text,
/// smaller windows) show one at a time, with a button back to the list.
struct WideListDetailPane<ListContent: View, Detail: View, Placeholder: View, NowPlaying: View>: View {
    /// Below this pane width the list and detail no longer fit side by side.
    static var minimumSideBySideWidth: CGFloat { 640 }

    let identifier: String
    let hasSelection: Bool
    /// False for an empty library: the list's own empty state then takes the whole pane.
    var showsDetailColumn = true
    let onBackToList: () -> Void
    /// Now Playing takes the detail column; the detail stays alive underneath so closing
    /// the player returns to it unchanged.
    var showsNowPlaying = false
    @ViewBuilder let list: () -> ListContent
    @ViewBuilder let detail: () -> Detail
    @ViewBuilder let placeholder: () -> Placeholder
    @ViewBuilder let nowPlaying: () -> NowPlaying

    @State private var width: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isSideBySide: Bool { width == 0 || width >= Self.minimumSideBySideWidth }

    private var listWidth: CGFloat {
        let share: CGFloat = dynamicTypeSize.isAccessibilitySize ? 0.48 : 0.42
        return min(max(width * share, 350), 460)
    }

    var body: some View {
        Group {
            if isSideBySide {
                HStack(spacing: 0) {
                    listColumn
                        .frame(width: showsDetailColumn || showsNowPlaying ? listWidth : nil)
                        .frame(maxWidth: .infinity)
                    if showsDetailColumn || showsNowPlaying {
                        Divider()
                            .ignoresSafeArea()
                        ZStack {
                            if showsDetailColumn {
                                detailColumn
                                    .allowsHitTesting(!showsNowPlaying)
                                    .accessibilityHidden(showsNowPlaying)
                            }
                            if showsNowPlaying { nowPlayingColumn }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            } else {
                // One column: keep the list alive underneath so its scroll position survives.
                let coversList = (hasSelection && showsDetailColumn) || showsNowPlaying
                ZStack {
                    listColumn
                        .opacity(coversList ? 0 : 1)
                        .allowsHitTesting(!coversList)
                        .accessibilityHidden(coversList)
                    if hasSelection && showsDetailColumn {
                        detailColumn
                            .safeAreaInset(edge: .top, spacing: 0) { backToListBar }
                            .allowsHitTesting(!showsNowPlaying)
                            .accessibilityHidden(showsNowPlaying)
                    }
                    if showsNowPlaying { nowPlayingColumn }
                }
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.9), value: showsNowPlaying)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private var nowPlayingColumn: some View {
        nowPlaying()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("pane.nowPlaying")
            .transition(.opacity.combined(with: .move(edge: .bottom)))
            .zIndex(1)
    }

    private var listColumn: some View {
        list()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("pane.\(identifier).list")
    }

    @ViewBuilder
    private var detailColumn: some View {
        Group {
            if hasSelection {
                detail()
            } else {
                placeholder()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pane.\(identifier).detail")
    }

    private var backToListBar: some View {
        HStack {
            Button(action: onBackToList) {
                Label("Back to List", systemImage: "chevron.backward")
                    .font(.body.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("pane.\(identifier).back")
            Spacer()
        }
        .padding(.horizontal, 16)
        .background(MartianTheme.background)
    }
}

// MARK: - Audiobooks

struct WideAudiobooksPane<ListContent: View, NowPlaying: View>: View {
    @ObservedObject var libraryViewModel: LibraryViewModel
    var navigation: AdaptiveNavigationModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    var showsNowPlaying = false
    @ViewBuilder let list: () -> ListContent
    @ViewBuilder let nowPlaying: () -> NowPlaying

    @State private var selectedBook: Audiobook?

    private var isLibraryEmpty: Bool {
        libraryViewModel.audiobooks.isEmpty && libraryViewModel.filterOption == .all
    }

    var body: some View {
        WideListDetailPane(
            identifier: "audiobooks",
            hasSelection: selectedBook != nil,
            showsDetailColumn: !isLibraryEmpty,
            onBackToList: { navigation.selectAudiobook(nil) },
            showsNowPlaying: showsNowPlaying,
            list: list,
            detail: {
                if let book = selectedBook {
                    NavigationStack {
                        AudiobookDetailView(
                            audiobook: book,
                            playerViewModel: playerViewModel,
                            presentationViewModel: presentationViewModel,
                            isPane: true
                        )
                    }
                    .id(book.objectID)
                }
            },
            placeholder: {
                ContentUnavailableView(
                    "Select an Audiobook",
                    systemImage: "books.vertical",
                    description: Text("Its details and chapters appear here.")
                )
                .background(MartianTheme.background.ignoresSafeArea())
            },
            nowPlaying: nowPlaying
        )
        .onChange(of: navigation.selectedAudiobookID, initial: true) { _, _ in
            selectedBook = Self.book(for: navigation.selectedAudiobookID, in: libraryViewModel.audiobooks)
        }
        // A deleted book, or one the listening filter hides, leaves the detail column.
        // dropFirst: the first value is the list as it stands, not a change to it.
        .onReceive(libraryViewModel.$audiobooks.dropFirst()) { books in
            navigation.resolveAudiobookSelection(availableIDs: books.compactMap(\.id))
            selectedBook = Self.book(for: navigation.selectedAudiobookID, in: books)
        }
    }

    private static func book(for id: UUID?, in books: [Audiobook]) -> Audiobook? {
        guard let id else { return nil }
        return books.first { $0.id == id && !$0.isDeleted && $0.managedObjectContext != nil }
    }
}

// MARK: - Podcasts

struct WidePodcastsPane<ListContent: View, NowPlaying: View>: View {
    @ObservedObject var podcastViewModel: PodcastViewModel
    var navigation: AdaptiveNavigationModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    var showsNowPlaying = false
    @ViewBuilder let list: () -> ListContent
    @ViewBuilder let nowPlaying: () -> NowPlaying

    @State private var selectedPodcast: Podcast?

    var body: some View {
        WideListDetailPane(
            identifier: "podcasts",
            hasSelection: selectedPodcast != nil,
            showsDetailColumn: !podcastViewModel.podcasts.isEmpty,
            onBackToList: { navigation.selectPodcast(nil) },
            showsNowPlaying: showsNowPlaying,
            list: list,
            detail: {
                if let podcast = selectedPodcast {
                    NavigationStack {
                        PodcastPreviewView(
                            podcast: podcast,
                            podcastViewModel: podcastViewModel,
                            playerViewModel: playerViewModel,
                            presentationViewModel: presentationViewModel
                        )
                    }
                    .id(podcast.objectID)
                }
            },
            placeholder: {
                ContentUnavailableView(
                    "Select a Show",
                    systemImage: "mic",
                    description: Text("Its episodes appear here.")
                )
                .background(MartianTheme.background.ignoresSafeArea())
            },
            nowPlaying: nowPlaying
        )
        .onChange(of: navigation.selectedPodcastID, initial: true) { _, _ in
            selectedPodcast = Self.podcast(for: navigation.selectedPodcastID, in: podcastViewModel.podcasts)
        }
        // An unsubscribed show leaves the detail column.
        .onReceive(podcastViewModel.$podcasts.dropFirst()) { podcasts in
            navigation.resolvePodcastSelection(availableIDs: podcasts.compactMap(\.id))
            selectedPodcast = Self.podcast(for: navigation.selectedPodcastID, in: podcasts)
        }
    }

    private static func podcast(for id: UUID?, in podcasts: [Podcast]) -> Podcast? {
        guard let id else { return nil }
        return podcasts.first { $0.id == id && !$0.isDeleted && $0.managedObjectContext != nil }
    }
}

// MARK: - Podcast row routing

extension View {
    /// Wide iPad windows open the show beside the list; compact keeps `compactLink`'s push.
    func podcastDetailRoute<Link: View>(id: UUID?, @ViewBuilder compactLink: () -> Link) -> some View {
        modifier(PodcastDetailRoute(id: id, compactLink: compactLink()))
    }
}

private struct PodcastDetailRoute<Link: View>: ViewModifier {
    let id: UUID?
    let compactLink: Link
    @Environment(\.libraryDetailRouter) private var router

    func body(content: Content) -> some View {
        if let router, let id {
            content
                .contentShape(Rectangle())
                .onTapGesture { router.showPodcast(id) }
                .modifier(SelectedRowHighlight(isSelected: router.selectedPodcastID == id))
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Shows episodes")
                .accessibilityAction { router.showPodcast(id) }
                .accessibilityIdentifier("podcast.details.\(id.uuidString)")
        } else {
            content.background(compactLink)
        }
    }
}
