//
//  EpisodeListView.swift
//  Audara
//
//  Created on 2025-12-29.
//  TASK-303: Episode List View Implementation
//
//  View for displaying episodes of a specific podcast
//

import SwiftUI
import CoreData
import Combine

struct EpisodeListView: View {

    @Environment(\.appAccent) private var appAccent

    @ObservedObject var podcast: Podcast
    @ObservedObject var viewModel: PodcastViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel

    @State private var searchText = ""
    @State private var selectedFilter: EpisodeFilter = .all
    @State private var isSerialShow = false
    @State private var showDownloadError = false
    @State private var downloadErrorMessage = ""
    @State private var podcastToUnsubscribe: Podcast?
    @State private var filteredEpisodes: [Episode] = []
    @State private var filterCounts: [EpisodeFilter: Int] = [:]
    @AppStorage("autoDownloadNewEpisodes") private var autoDownloadNewEpisodes = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            // Background gradient
            MartianTheme.backgroundGradient
                .ignoresSafeArea()

            if viewModel.episodes.isEmpty {
                VStack(spacing: 20) {
                    PodcastHeader(podcast: podcast)
                    Text("No episodes available")
                        .font(MartianTheme.Typography.rowMeta)
                        .foregroundColor(MartianTheme.textSecondary)
                        .padding(.top, 40)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.top, 8)
            } else {
                List {
                    // Podcast header row (scrolls with content)
                    VStack(spacing: 16) {
                        PodcastHeader(podcast: podcast)

                        // Filter chips
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(EpisodeFilter.allCases, id: \.self) { filter in
                                    FilterChip(
                                        label: filter.rawValue,
                                        icon: filter.systemImage,
                                        count: filterCounts[filter] ?? 0,
                                        isSelected: selectedFilter == filter
                                    ) {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            selectedFilter = filter
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 4)
                        }

                        Toggle(isOn: autoDownloadBinding) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Auto-download new episodes")
                                    .foregroundColor(MartianTheme.textPrimary)
                                Text("Override for this podcast")
                                    .font(MartianTheme.Typography.rowMeta)
                                    .foregroundColor(MartianTheme.textSecondary)
                            }
                        }
                        .disabled(!autoDownloadNewEpisodes)

                        HStack {
                            Button {
                                downloadAllEpisodes()
                            } label: {
                                Label("Download All", systemImage: "arrow.down.circle")
                                    .font(MartianTheme.Typography.rowTitle)
                                    .foregroundColor(appAccent)
                            }
                            .disabled(!hasDownloadableEpisodes)
                            .opacity(hasDownloadableEpisodes ? 1.0 : 0.5)

                            Spacer()

                            Button {
                                viewModel.markAllAsPlayed(for: podcast)
                            } label: {
                                Label("Mark All Played", systemImage: "checkmark.circle")
                                    .font(MartianTheme.Typography.rowTitle)
                                    .foregroundColor(appAccent)
                            }
                            .disabled(!hasUnplayedEpisodes)
                            .opacity(hasUnplayedEpisodes ? 1.0 : 0.5)
                        }
                    }
                    .textCase(nil)
                    // Zero leading/trailing insets intentional: header spans full list width.
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)

                    ForEach(Array(filteredEpisodes.enumerated()), id: \.element.objectID) { index, episode in
                        EpisodeRow(
                            episode: episode,
                            viewModel: viewModel,
                            playerViewModel: playerViewModel,
                            presentationViewModel: presentationViewModel,
                            isSerial: isSerialShow,
                            onShowDetail: { playEpisode(for: $0) }
                        )
                            .martianStandardListRow()
                            .episodeRowActions(episode: episode, provider: viewModel)
                            .onAppear {
                                viewModel.loadMoreEpisodesIfNeeded(currentIndex: index)
                            }
                    }

                    if viewModel.isLoadingMoreEpisodes {
                        HStack {
                            Spacer()
                            VStack(spacing: 12) {
                                ProgressView()
                                    .scaleEffect(1.2)
                                Text("Loading more episodes...")
                                    .font(MartianTheme.Typography.rowMeta)
                                    .foregroundColor(MartianTheme.textSecondary)
                            }
                            Spacer()
                        }
                        .frame(height: 80)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
                .martianListScaffold()
            }
        }
        .refreshable {
            await viewModel.refreshPodcast(podcast)
        }
        .navigationTitle(podcast.title ?? "Episodes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        podcastToUnsubscribe = podcast
                    } label: {
                        Label("Unsubscribe", systemImage: "minus.circle")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                        .foregroundColor(MartianTheme.textPrimary)
                }
            }
        }
        .searchable(text: $searchText, prompt: "Search episodes")
        .alert("Download Error", isPresented: $showDownloadError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(downloadErrorMessage)
        }
        .alert(item: $podcastToUnsubscribe) { podcast in
            Alert(
                title: Text("Unsubscribe from Podcast"),
                message: Text("Stop subscribing to '\(podcast.title ?? "Unknown")'?\n\nAll episodes and downloads will be removed."),
                primaryButton: .destructive(Text("Unsubscribe")) {
                    viewModel.unsubscribe(from: podcast)
                    dismiss()
                },
                secondaryButton: .cancel()
            )
        }
        .onAppear {
            viewModel.loadEpisodes(for: podcast)
            recomputeFilteredEpisodes()
            recomputeFilterCounts()
            recomputeIsSerial()
        }
        .onChange(of: searchText) { _, _ in recomputeFilteredEpisodes() }
        .onChange(of: selectedFilter) { _, _ in recomputeFilteredEpisodes() }
        .onChange(of: viewModel.episodes) { _, _ in
            recomputeFilteredEpisodes()
            recomputeFilterCounts()
            recomputeIsSerial()
        }
    }

    /// Resolved once per episode load so rows never scan `podcast.episodes` while drawing.
    private func recomputeIsSerial() {
        let interval = PerformanceLogger.shared.beginInterval("PodcastEpisodeOrdering.isSerial")
        isSerialShow = PodcastEpisodeOrdering.isSerialUsingStore(podcast: podcast)
        PerformanceLogger.shared.endInterval(interval, result: "serial=\(isSerialShow)", items: 1, budgetMs: 5)
    }

    private func recomputeFilteredEpisodes() {
        let categoryFiltered: [Episode]
        switch selectedFilter {
        case .all:
            categoryFiltered = viewModel.episodes
        case .new:
            categoryFiltered = viewModel.episodes.filter { $0.isNew && !$0.isPlayed }
        case .downloaded:
            categoryFiltered = viewModel.episodes.filter { $0.localFileURL != nil }
        case .favorites:
            categoryFiltered = viewModel.episodes.filter { $0.isFavorite }
        }

        if searchText.isEmpty {
            filteredEpisodes = categoryFiltered
        } else {
            filteredEpisodes = categoryFiltered.filter { episode in
                (episode.title?.localizedCaseInsensitiveContains(searchText) ?? false) ||
                (episode.desc?.localizedCaseInsensitiveContains(searchText) ?? false)
            }
        }
    }

    private func recomputeFilterCounts() {
        let episodes = viewModel.episodes
        filterCounts = [
            .all:        episodes.count,
            .new:        episodes.lazy.filter { $0.isNew && !$0.isPlayed }.count,
            .downloaded: episodes.lazy.filter { $0.localFileURL != nil }.count,
            .favorites:  episodes.lazy.filter { $0.isFavorite }.count
        ]
    }

    private var autoDownloadBinding: Binding<Bool> {
        Binding(
            get: { podcast.autoDownload },
            set: { enabled in
                viewModel.setAutoDownload(enabled, for: podcast)
            }
        )
    }

    /// Doesn't consider in-flight downloads (reading them here would make the whole
    /// list observe the download manager); `downloadAllEpisodes` skips those at tap time.
    private var hasDownloadableEpisodes: Bool {
        viewModel.episodes.contains { !isDownloaded($0) }
    }

    private var hasUnplayedEpisodes: Bool {
        viewModel.episodes.contains { !$0.isPlayed }
    }

    private func downloadAllEpisodes() {
        var failures: [String] = []

        for episode in viewModel.episodes where !isDownloaded(episode) && !isDownloading(episode) {
            do {
                try PodcastDownloadManager.shared.downloadEpisode(episode)
            } catch {
                let title = episode.title ?? "Unknown Episode"
                failures.append("\(title): \(error.localizedDescription)")
            }
        }

        if !failures.isEmpty {
            downloadErrorMessage = failures.joined(separator: "\n")
            showDownloadError = true
        }
    }

    private func isDownloaded(_ episode: Episode) -> Bool {
        episode.localFileURL != nil
    }

    private func isDownloading(_ episode: Episode) -> Bool {
        guard let id = episode.id else { return false }
        return PodcastDownloadManager.shared.activeDownloads[id] != nil
    }

    private func playEpisode(for episode: Episode) {
        presentationViewModel.showEpisodePreview(episode)
    }
}

// MARK: - Podcast Header

struct PodcastHeader: View {
    let podcast: Podcast
    @State private var showFullDescription = false
    @Environment(\.appAccent) private var appAccent

    var body: some View {
        VStack(spacing: 12) {
            PodcastArtworkThumbnail(
                cacheKey: podcast.id?.uuidString ?? "",
                artworkData: podcast.artworkData,
                artworkURL: podcast.artworkURL,
                size: 120,
                cornerRadius: 12,
                placeholderSymbolFont: .system(size: 40),
                showsFavoriteBadge: podcast.isFavorite
            )
            .shadow(color: .black.opacity(0.2), radius: 8, x: 0, y: 4)

            VStack(spacing: 6) {
                MediaPrimaryTitleText(text: podcast.title ?? "Unknown Podcast")
                    .multilineTextAlignment(.center)

                if let author = podcast.author {
                    MediaSecondaryIdentityText(text: author)
                }

                // Podcast description with Show More/Less toggle
                if let desc = podcast.desc, !desc.isEmpty {
                    VStack(spacing: 4) {
                        Text(desc)
                            .font(MartianTheme.Typography.rowDescription)
                            .foregroundColor(MartianTheme.textSecondary)
                            .lineLimit(showFullDescription ? nil : 3)
                            .multilineTextAlignment(.center)

                        if desc.count > 120 {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showFullDescription.toggle()
                                }
                            } label: {
                                Text(showFullDescription ? "Show Less" : "Show More")
                                    .font(MartianTheme.Typography.chip)
                                    .foregroundColor(appAccent)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
        .padding(.vertical, 12)
    }
}

// MARK: - Episode Row

struct PodcastEpisodeRowContent: View {
    @Environment(\.appAccent) private var appAccent
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    var contextLabel: String? = nil
    let description: String?
    let pubDate: Date?
    let duration: TimeInterval
    var isPlayed: Bool = false
    /// Id and saved state of this episode's download; nil id for items that cannot download.
    var downloadEpisodeId: UUID? = nil
    var download: EpisodeDownloadPersistedState = .none
    var isNew: Bool = false
    var isFavorite: Bool = false
    var syncState: EpisodeWatchSyncState? = nil
    var playbackProgress: Double = 0
    var onReenableSync: ((UUID) -> Void)? = nil
    var showsLeadingArtwork: Bool = false
    var artworkPodcast: Podcast? = nil

    var body: some View {
        HStack(spacing: showsLeadingArtwork ? 12 : 0) {
            if showsLeadingArtwork {
                leadingArtwork
                    .martianPlayedArtwork(isPlayed)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(MartianTheme.Typography.listRowTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)

                if let contextLabel, !contextLabel.isEmpty {
                    Text(contextLabel)
                        .font(MartianTheme.Typography.rowMeta.weight(.semibold))
                        .foregroundColor(appAccent)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .multilineTextAlignment(.leading)
                }

                episodeMetadata

                if let description, !description.isEmpty {
                    Text(description)
                        .font(.footnote)
                        .foregroundStyle(MartianTheme.textSecondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .multilineTextAlignment(.leading)
                }

                if FeatureFlags.watchSyncEnabled, let syncState, syncState.shouldSync || syncState.state?.lowercased() == "removed" {
                    EpisodeWatchSyncChip(syncState: syncState, onReenableSync: onReenableSync)
                }

                EpisodeDownloadFailureLine(episodeId: downloadEpisodeId, persisted: download)

                if playbackProgress > 0 {
                    ProgressView(value: playbackProgress)
                }
            }
        }
    }

    private var episodeMetadata: some View {
        let dateAndDuration = dateAndDuration
        return HStack(spacing: 6) {
            if !dateAndDuration.isEmpty {
                Text(dateAndDuration)
                    .font(MartianTheme.Typography.listRowMeta)
                    .foregroundStyle(MartianTheme.textSecondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
            }
            if isPlayed {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(MartianTheme.textSecondary)
                    .accessibilityLabel("Played")
            }
            if downloadEpisodeId != nil {
                EpisodeDownloadGlyph(episodeId: downloadEpisodeId, persisted: download)
            }
            if isFavorite {
                Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundStyle(.yellow)
                    .accessibilityLabel("Favorite")
            }
        }
    }

    private var dateAndDuration: String {
        let date = pubDate?.formatted(date: .abbreviated, time: .omitted) ?? ""
        let length = formatDuration(duration)
        return [date, length].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder
    private var leadingArtwork: some View {
        if let podcast = artworkPodcast {
            PodcastArtworkThumbnail(
                cacheKey: podcast.id?.uuidString ?? podcast.objectID.uriRepresentation().absoluteString,
                artworkData: podcast.artworkData,
                artworkURL: podcast.artworkURL,
                size: 48,
                cornerRadius: 8,
                showsFavoriteBadge: podcast.isFavorite
            )
            .adSkipBadge(episodeID: downloadEpisodeId, size: 16)
        } else {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(MartianTheme.Fill.picker)
                .frame(width: 48, height: 48)
                .overlay {
                    Image(systemName: "waveform")
                        .foregroundColor(MartianTheme.textSecondary)
                }
        }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        guard duration.isFinite, duration > 0, duration < Double(Int.max) else { return "" }
        let hours = Int(duration) / 3600
        let minutes = Int(duration) / 60 % 60

        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }
}

/// One app-wide observer of Core Data context changes for rows that keep a plain snapshot of
/// managed objects. Each notification is read once into a set of object IDs; a row then asks
/// whether any of its own IDs are in it. Observing the notification in every row instead made
/// each row walk every changed object (thousands during a feed refresh, several per second
/// while audio plays) for every visible row.
@MainActor
final class ManagedObjectChangeFeed {
    static let shared = ManagedObjectChangeFeed()

    struct Change {
        let ids: Set<NSManagedObjectID>
        let invalidatedAll: Bool

        func touches(_ dependencies: Set<NSManagedObjectID>) -> Bool {
            invalidatedAll || !ids.isDisjoint(with: dependencies)
        }
    }

    let publisher = PassthroughSubject<Change, Never>()
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextObjectsDidChange, object: nil, queue: nil
        ) { [weak self] notification in
            let change = Self.change(from: notification)
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.publisher.send(change) }
            } else {
                DispatchQueue.main.async { self?.publisher.send(change) }
            }
        }
    }

    nonisolated static func change(from notification: Notification) -> Change {
        let info = notification.userInfo ?? [:]
        var ids = Set<NSManagedObjectID>()
        for key in [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey,
                    NSRefreshedObjectsKey, NSInvalidatedObjectsKey] {
            guard let objects = info[key] as? NSSet else { continue }
            for case let object as NSManagedObject in objects { ids.insert(object.objectID) }
        }
        return Change(ids: ids, invalidatedAll: info[NSInvalidatedAllObjectsKey] != nil)
    }
}

/// Captured on appearance/change, never by a rendering accessor. Managed objects stay
/// available to actions, while identity, artwork and relationship values are plain data.
struct EpisodePresentationSnapshot {
    var id: UUID?
    var title = "Episode"
    var podcastTitle = "Podcast"
    var description: String?
    /// One-line plain-text preview, built once at capture time (never in a row's body).
    var descriptionSnippet: String?
    var pubDate: Date?
    var duration: TimeInterval = 0
    var currentTime: TimeInterval = 0
    var isPlayed = false
    var isDownloaded = false
    var isNew = false
    var isFavorite = false
    /// Show artwork (stored bytes and link).
    var artworkData: Data?
    var artworkURL: String?
    /// The episode's own artwork when it differs from the show's; see `EpisodeArtworkSelection`.
    var episodeArtworkURL: String?
    var artworkCacheKey = ""
    var contextLabel: String?
    var syncState: EpisodeWatchSyncState?
    var podcastObjectID: NSManagedObjectID?
    /// Saved download state; live progress is read by `EpisodeDownloadGlyph` and friends.
    var download = EpisodeDownloadPersistedState.none
    var downloadObjectID: NSManagedObjectID?

    var progress: Double {
        guard duration > 0, duration.isFinite, currentTime.isFinite else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    /// Spoken summary for a row: title, show and what is left to hear.
    func accessibilitySummary(showTitle: String?) -> String {
        var parts = [title]
        if let showTitle, !showTitle.isEmpty { parts.append(showTitle) }
        if isPlayed { parts.append("Played") }
        else if duration.isFinite, duration > 0 {
            let remaining = max(0, duration - (currentTime.isFinite ? currentTime : 0))
            let minutes = Int((remaining / 60).rounded(.up))
            parts.append(minutes >= 60 ? "\(minutes / 60) hours \(minutes % 60) minutes left" : "\(minutes) minutes left")
        }
        return parts.joined(separator: ", ")
    }

    func isAffected(by change: ManagedObjectChangeFeed.Change, episodeID: NSManagedObjectID) -> Bool {
        // A download row captured before its first save still has a temporary id; its later
        // changes arrive under the permanent one, so follow every change until it is re-captured.
        if downloadObjectID?.isTemporaryID == true { return true }
        return change.touches(Set([episodeID, podcastObjectID, syncState?.objectID, downloadObjectID].compactMap { $0 }))
    }

    static func snippet(from html: String?) -> String? {
        guard let html, !html.isEmpty else { return nil }
        // Bound the work: only the start of the notes can appear in a one-line preview.
        let text = String(html.prefix(600)).strippingHTMLTags()
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return text.isEmpty ? nil : String(text.prefix(240))
    }

    @MainActor
    static func capture(_ episode: Episode, isSerial: Bool = false) -> Self {
        let podcast = episode.podcast
        let artwork = EpisodeArtworkSelection.resolve(for: episode)
        return Self(
            id: episode.id,
            title: episode.title ?? "Unknown Episode",
            podcastTitle: podcast?.title ?? "Unknown Podcast",
            description: episode.desc,
            descriptionSnippet: Self.snippet(from: episode.desc),
            pubDate: episode.pubDate,
            duration: episode.duration,
            currentTime: episode.currentTime,
            isPlayed: episode.isPlayed,
            isDownloaded: episode.playableFileURL != nil,
            isNew: episode.isNew,
            isFavorite: episode.isFavorite,
            artworkData: artwork.showData,
            artworkURL: artwork.showURL,
            episodeArtworkURL: artwork.episodeURL,
            artworkCacheKey: episode.id?.uuidString ?? episode.objectID.uriRepresentation().absoluteString,
            contextLabel: PodcastEpisodeOrdering.serialContextLabel(for: episode, isSerial: isSerial),
            syncState: episode.watchSyncState,
            podcastObjectID: podcast?.objectID,
            download: .capture(episode),
            downloadObjectID: episode.download?.objectID
        )
    }
}

struct EpisodeRow: View {
    @ObservedObject var episode: Episode
    /// Used only by actions. Not observed: every published change of the view model
    /// (loading pages, refresh state, counts) would otherwise re-render every row.
    let viewModel: PodcastViewModel
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    var isSerial: Bool = false
    var onShowDetail: ((Episode) -> Void)? = nil
    var onAddToPlaylist: (() -> Void)? = nil
    var showsPodcastTitle = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var snapshot = EpisodePresentationSnapshot()

    var body: some View {
        rowLayout {
            VStack(alignment: .leading, spacing: 8) {
            Button {
                if let onShowDetail { onShowDetail(episode) }
                else { presentationViewModel.showEpisodePreview(episode) }
            } label: {
                HStack(alignment: .top, spacing: MartianTheme.Layout.rowContentSpacing) {
                if !dynamicTypeSize.isAccessibilitySize {
                    PodcastArtworkThumbnail(cacheKey: snapshot.artworkCacheKey,
                                            artworkData: snapshot.artworkData, artworkURL: snapshot.artworkURL,
                                            episodeArtworkURL: snapshot.episodeArtworkURL,
                                            size: MartianTheme.Layout.rowArtworkSize,
                                            cornerRadius: MartianTheme.Layout.rowArtworkCornerRadius)
                        .martianPlayedArtwork(snapshot.isPlayed)
                        .adSkipBadge(episodeID: snapshot.id)
                        .accessibilityHidden(true)
                }
                PodcastEpisodeRowContent(
                    title: snapshot.title,
                    contextLabel: showsPodcastTitle ? snapshot.podcastTitle : snapshot.contextLabel,
                    description: snapshot.descriptionSnippet,
                    pubDate: snapshot.pubDate,
                    duration: snapshot.duration,
                    isPlayed: snapshot.isPlayed,
                    downloadEpisodeId: snapshot.id,
                    download: snapshot.download,
                    isNew: snapshot.isNew,
                    isFavorite: snapshot.isFavorite,
                    playbackProgress: snapshot.progress
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(snapshot.accessibilitySummary(showTitle: showsPodcastTitle ? snapshot.podcastTitle : snapshot.contextLabel))
            .accessibilityHint("Opens details")
            .accessibilityIdentifier("episode.details.\(snapshot.id?.uuidString ?? "unknown")")

            if FeatureFlags.watchSyncEnabled, let state = snapshot.syncState,
               state.shouldSync || state.state?.lowercased() == "removed" {
                EpisodeWatchSyncChip(syncState: state, onReenableSync: {
                    WatchSyncCoordinator.shared.resetEpisodeSyncState(for: $0)
                })
            }

            }
            if dynamicTypeSize.isAccessibilitySize {
                Menu {
                    episodeMenuItems
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Actions for \(snapshot.title)")
                .accessibilityIdentifier("episode.actions.\(snapshot.id?.uuidString ?? "unknown")")
            } else {
                NowPlayingRowMarker(playerViewModel: playerViewModel, playableId: snapshot.id)
            }
        }
        .martianRowSurface()
        .contextMenu { episodeMenuItems }
        .accessibilityActions { episodeMenuItems }
        .onAppear { refreshSnapshot() }
        .onChange(of: isSerial) { _, _ in refreshSnapshot() }
        .onReceive(ManagedObjectChangeFeed.shared.publisher) { change in
            if snapshot.isAffected(by: change, episodeID: episode.objectID) { refreshSnapshot() }
        }
    }

    private func togglePlayed() {
        if episode.isPlayed { viewModel.markAsUnplayed(episode) }
        else { viewModel.markAsPlayed(episode) }
    }

    @ViewBuilder private var episodeMenuItems: some View {
        RowPlayMenuButton(playerViewModel: playerViewModel, playableId: snapshot.id,
                          hasProgress: snapshot.currentTime > 0, onPlay: playEpisode)
        if FeatureFlags.playlistsEnabled, let onAddToPlaylist {
            Button(action: onAddToPlaylist) {
                Label("Add to Playlist", systemImage: "text.badge.plus")
            }
        }
        Button { togglePlayed() } label: {
            Label(snapshot.isPlayed ? "Mark Unplayed" : "Mark Played", systemImage: snapshot.isPlayed ? "circle" : "checkmark.circle")
        }
        Button { viewModel.toggleFavorite(episode) } label: {
            Label(snapshot.isFavorite ? "Unfavorite Episode" : "Favorite Episode", systemImage: snapshot.isFavorite ? "star.slash" : "star")
        }
        EpisodeDownloadMenuItems(episode: episode, persisted: snapshot.download)
        Button { presentationViewModel.showEpisodePreview(episode) } label: {
            Label("Episode Details", systemImage: "info.circle")
        }
    }

    private var rowLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
    }

    private func refreshSnapshot() {
        guard !episode.isDeleted else { return }
        snapshot = .capture(episode, isSerial: isSerial)
    }

    private func playEpisode() {
        guard !playerViewModel.isLoading else { return }
        if playerViewModel.currentPlayable?.playableId == snapshot.id {
            if !playerViewModel.isPlaying { playerViewModel.play() }
            presentationViewModel.presentFullScreenPlayer()
            return
        }
        let interactionId = PerformanceLogger.shared.startPlaybackSelectionInteraction(for: episode)
        presentationViewModel.presentFullScreenPlayer(interactionId: interactionId)
        playerViewModel.loadFreshAndPlay(episode, interactionId: interactionId)
    }
}

// MARK: - Episode Filter

enum EpisodeFilter: String, CaseIterable {
    case all = "All"
    case new = "New"
    case downloaded = "Downloaded"
    case favorites = "Favorites"

    var systemImage: String {
        switch self {
        case .all: return "list.bullet"
        case .new: return "sparkles"
        case .downloaded: return "arrow.down.circle.fill"
        case .favorites: return "star.fill"
        }
    }
}

// MARK: - Filter Chip

struct FilterChip: View {
    @Environment(\.appAccent) private var appAccent
    let label: String
    let icon: String
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(MartianTheme.Typography.chip)
                Text(label)
                    .font(MartianTheme.Typography.chip)
                if count > 0 {
                    Text("\(count)")
                        .font(MartianTheme.Typography.ctaSmall)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(isSelected ? .white.opacity(0.3) : MartianTheme.textSecondary.opacity(0.3))
                        )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(isSelected ? appAccent : MartianTheme.Fill.picker)
            )
            .foregroundColor(isSelected ? .white : MartianTheme.textSecondary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Episode List") {
    EpisodeListPreview()
}

#Preview("Episode Row") {
    EpisodeRowPreview()
}

private struct EpisodeListPreview: View {
    var body: some View {
        let context = PersistenceController.preview.container.viewContext
        let podcast = makePreviewPodcast(context: context)
        let presentationViewModel = PlayerPresentationViewModel()

        NavigationStack {
            EpisodeListView(
                podcast: podcast,
                viewModel: PodcastViewModel.preview,
                playerViewModel: PlayerViewModel(viewContext: context),
                presentationViewModel: presentationViewModel
            )
        }
    }

    private func makePreviewPodcast(context: NSManagedObjectContext) -> Podcast {
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.title = "The Daily"
        podcast.author = "The New York Times"
        return podcast
    }
}

private struct EpisodeRowPreview: View {
    var body: some View {
        let context = PersistenceController.preview.container.viewContext
        let episode = makePreviewEpisode(context: context)
        let presentationViewModel = PlayerPresentationViewModel()

        EpisodeRow(
            episode: episode,
            viewModel: PodcastViewModel.preview,
            playerViewModel: PlayerViewModel(viewContext: context),
            presentationViewModel: presentationViewModel
        )
        .padding()
        .background(MartianTheme.backgroundGradient)
    }

    private func makePreviewEpisode(context: NSManagedObjectContext) -> Episode {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.title = "The Sunday Read: 'The Untold Story of the Bold Venture'"
        episode.desc = "A deep dive into one of the most ambitious projects in American history..."
        episode.pubDate = Date()
        episode.duration = 3600
        episode.isNew = true
        return episode
    }
}
#endif
