import Foundation
import CoreData

struct PodcastEpisodeSection<Item>: Identifiable {
    enum Kind: Hashable {
        case season(Int)
        case episodes
    }

    let kind: Kind
    let title: String
    let items: [Item]

    var id: String {
        switch kind {
        case .season(let number):
            return "season-\(number)"
        case .episodes:
            return "episodes"
        }
    }
}

enum PodcastEpisodeOrdering {
    static func normalizedShowType(_ rawValue: String?) -> String? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }

        let normalized = trimmed.lowercased()
        switch normalized {
        case "serial", "episodic":
            return normalized
        default:
            return nil
        }
    }

    static func hasNumbering(in episodes: [Episode]) -> Bool {
        episodes.contains { $0.seasonNumber != nil || $0.episodeNumber != nil }
    }

    static func isSerial(podcast: Podcast, episodes: [Episode]? = nil) -> Bool {
        let resolvedEpisodes = episodes ?? (podcast.episodes?.allObjects as? [Episode]) ?? []
        return isSerial(showType: podcast.showType, hasNumbering: hasNumbering(in: resolvedEpisodes))
    }

    /// Same answer as `isSerial(podcast:)` without loading the show's episodes: shows that
    /// declare their type need no lookup, and the numbering fallback asks the store for at
    /// most one numbered episode. Use this from screens; cost doesn't grow with show size.
    static func isSerialUsingStore(podcast: Podcast) -> Bool {
        switch normalizedShowType(podcast.showType) {
        case "serial": return true
        case "episodic": return false
        default: break
        }
        guard let context = podcast.managedObjectContext else { return false }
        let request = NSFetchRequest<NSManagedObjectID>(entityName: "Episode")
        request.resultType = .managedObjectIDResultType
        request.predicate = NSPredicate(
            format: "podcast == %@ AND (seasonNumber != nil OR episodeNumber != nil)", podcast
        )
        request.fetchLimit = 1
        return ((try? context.count(for: request)) ?? 0) > 0
    }

    static func isSerial(episode: Episode) -> Bool {
        guard let podcast = episode.podcast else { return false }
        return isSerial(podcast: podcast)
    }

    static func orderedEpisodes(for podcast: Podcast) -> [Episode] {
        let episodes = (podcast.episodes?.allObjects as? [Episode]) ?? []
        return orderedEpisodes(episodes, podcast: podcast)
    }

    static func orderedEpisodes(_ episodes: [Episode], podcast: Podcast?) -> [Episode] {
        guard let podcast else {
            return episodes.sorted(by: episodicDisplayPrecedes)
        }

        if isSerial(podcast: podcast, episodes: episodes) {
            return episodes.sorted(by: serialPrecedes)
        }

        return episodes.sorted(by: episodicDisplayPrecedes)
    }

    static func playbackOrderedEpisodes(for podcast: Podcast) -> [Episode] {
        let ordered = orderedEpisodes(for: podcast)
        guard !isSerial(podcast: podcast, episodes: ordered) else {
            return ordered
        }
        return Array(ordered.reversed())
    }

    /// Order episodes for Apple Watch sync. Serial shows sync in story order
    /// (season/episode ascending) so the watch fills from the start of the arc.
    /// Episodic shows sync newest-first, so the latest releases reach the watch
    /// before older back-catalogue episodes. This deliberately differs from
    /// `playbackOrderedEpisodes`, which reverses episodic shows to oldest-first
    /// for on-device "play next" behavior.
    static func watchSyncOrderedEpisodes(for podcast: Podcast) -> [Episode] {
        orderedEpisodes(for: podcast)
    }

    static func orderedPreviewEpisodes(_ episodes: [PreviewEpisode], showType: String?) -> [PreviewEpisode] {
        if isSerial(showType: showType, hasNumbering: hasNumbering(in: episodes)) {
            return episodes.sorted(by: previewSerialPrecedes)
        }

        return episodes.sorted(by: previewEpisodicDisplayPrecedes)
    }

    /// Convenience that resolves `isSerial` by scanning the episode's whole podcast.
    /// Never call this per row from a view body: compute `isSerial(podcast:)` once
    /// per list and use `serialContextLabel(for:isSerial:)`.
    static func serialContextLabel(for episode: Episode) -> String? {
        serialContextLabel(for: episode, isSerial: isSerial(episode: episode))
    }

    /// Label for an episode when the show's serial-ness is already known.
    /// Reads only the episode's own attributes (no relationship traversal).
    static func serialContextLabel(for episode: Episode, isSerial: Bool) -> String? {
        guard isSerial else { return nil }

        let season = episode.seasonNumber?.intValue
        let episodeNumber = episode.episodeNumber?.intValue

        return serialContextLabel(season: season, episodeNumber: episodeNumber)
    }

    static func serialContextLabel(for episode: PreviewEpisode, showType: String?) -> String? {
        let hasNumbering = episode.seasonNumber != nil || episode.episodeNumber != nil
        guard isSerial(showType: showType, hasNumbering: hasNumbering) else { return nil }

        return serialContextLabel(season: episode.seasonNumber, episodeNumber: episode.episodeNumber)
    }

    static func displaySections(
        for episodes: [Episode],
        showType: String?,
        isSearching: Bool
    ) -> [PodcastEpisodeSection<Episode>] {
        buildDisplaySections(
            episodes,
            showType: showType,
            isSearching: isSearching,
            hasNumbering: hasNumbering(in: episodes)
        ) { $0.seasonNumber?.intValue }
    }

    static func displaySections(
        for episodes: [PreviewEpisode],
        showType: String?,
        isSearching: Bool
    ) -> [PodcastEpisodeSection<PreviewEpisode>] {
        buildDisplaySections(
            episodes,
            showType: showType,
            isSearching: isSearching,
            hasNumbering: hasNumbering(in: episodes)
        ) { $0.seasonNumber }
    }

    static func hasNumbering(in episodes: [PreviewEpisode]) -> Bool {
        episodes.contains { $0.seasonNumber != nil || $0.episodeNumber != nil }
    }

    /// Core Data sort descriptors matching the in-memory sort order for paginated fetches.
    static func coreDataSortDescriptors(for podcast: Podcast?) -> [NSSortDescriptor] {
        if let podcast, isSerial(podcast: podcast) {
            return [
                NSSortDescriptor(key: "seasonNumber", ascending: true),
                NSSortDescriptor(key: "episodeNumber", ascending: true),
                NSSortDescriptor(key: "pubDate", ascending: true),
                NSSortDescriptor(key: "dateAdded", ascending: true)
            ]
        } else {
            return [
                NSSortDescriptor(key: "pubDate", ascending: false),
                NSSortDescriptor(key: "dateAdded", ascending: false)
            ]
        }
    }

    private static func isSerial(showType: String?, hasNumbering: Bool) -> Bool {
        let normalized = normalizedShowType(showType)
        if normalized == "serial" {
            return true
        }
        if normalized == "episodic" {
            return false
        }
        return hasNumbering
    }

    private static func serialContextLabel(season: Int?, episodeNumber: Int?) -> String? {
        switch (season, episodeNumber) {
        case let (season?, episode?):
            return "S\(season) E\(episode)"
        case let (season?, nil):
            return "Season \(season)"
        case let (nil, episode?):
            return "E\(episode)"
        case (nil, nil):
            return nil
        }
    }

    private static func buildDisplaySections<Item>(
        _ episodes: [Item],
        showType: String?,
        isSearching: Bool,
        hasNumbering: Bool,
        seasonNumber: (Item) -> Int?
    ) -> [PodcastEpisodeSection<Item>] {
        guard !episodes.isEmpty else { return [] }

        guard !isSearching, isSerial(showType: showType, hasNumbering: hasNumbering) else {
            return [
                PodcastEpisodeSection(
                    kind: .episodes,
                    title: "Episodes",
                    items: episodes
                )
            ]
        }

        var groupedBySeason: [Int: [Item]] = [:]
        var discoveredSeasons = Set<Int>()
        var ungroupedEpisodes: [Item] = []

        for episode in episodes {
            if let season = seasonNumber(episode) {
                groupedBySeason[season, default: []].append(episode)
                discoveredSeasons.insert(season)
            } else {
                ungroupedEpisodes.append(episode)
            }
        }

        guard !discoveredSeasons.isEmpty else {
            return [
                PodcastEpisodeSection(
                    kind: .episodes,
                    title: "Episodes",
                    items: episodes
                )
            ]
        }

        // Newest season first, matching the newest-first expectation set by
        // episodic shows. Episodes *within* a season stay in story order
        // (E1, E2, …) so a serial arc still reads front to back.
        var sections = discoveredSeasons.sorted(by: >).compactMap { season -> PodcastEpisodeSection<Item>? in
            guard let items = groupedBySeason[season], !items.isEmpty else { return nil }
            return PodcastEpisodeSection(
                kind: .season(season),
                title: "Season \(season)",
                items: items
            )
        }

        if !ungroupedEpisodes.isEmpty {
            sections.append(
                PodcastEpisodeSection(
                    kind: .episodes,
                    title: "Episodes",
                    items: ungroupedEpisodes
                )
            )
        }

        return sections
    }

    private static func previewSerialPrecedes(_ lhs: PreviewEpisode, _ rhs: PreviewEpisode) -> Bool {
        let lhsSeason = lhs.seasonNumber ?? Int.max
        let rhsSeason = rhs.seasonNumber ?? Int.max
        if lhsSeason != rhsSeason {
            return lhsSeason < rhsSeason
        }

        let lhsEpisode = lhs.episodeNumber ?? Int.max
        let rhsEpisode = rhs.episodeNumber ?? Int.max
        if lhsEpisode != rhsEpisode {
            return lhsEpisode < rhsEpisode
        }

        let lhsPubDate = lhs.pubDate ?? .distantPast
        let rhsPubDate = rhs.pubDate ?? .distantPast
        if lhsPubDate != rhsPubDate {
            return lhsPubDate < rhsPubDate
        }

        return lhs.id < rhs.id
    }

    private static func previewEpisodicDisplayPrecedes(_ lhs: PreviewEpisode, _ rhs: PreviewEpisode) -> Bool {
        let lhsPubDate = lhs.pubDate ?? .distantPast
        let rhsPubDate = rhs.pubDate ?? .distantPast
        if lhsPubDate != rhsPubDate {
            return lhsPubDate > rhsPubDate
        }

        return lhs.id < rhs.id
    }

    static func automaticOnDeckPrecedes(_ lhs: Episode?, _ rhs: Episode?) -> Bool {
        switch (lhs, rhs) {
        case let (lhs?, rhs?):
            if let lhsPodcast = lhs.podcast,
               let rhsPodcast = rhs.podcast,
               lhsPodcast.objectID == rhsPodcast.objectID,
               isSerial(podcast: lhsPodcast) {
                return serialPrecedes(lhs, rhs)
            }

            return episodicDisplayPrecedes(lhs, rhs)
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case (.none, .none):
            return false
        }
    }

    static func serialPrecedes(_ lhs: Episode, _ rhs: Episode) -> Bool {
        let lhsSeason = lhs.seasonNumber?.intValue ?? Int.max
        let rhsSeason = rhs.seasonNumber?.intValue ?? Int.max
        if lhsSeason != rhsSeason {
            return lhsSeason < rhsSeason
        }

        let lhsEpisode = lhs.episodeNumber?.intValue ?? Int.max
        let rhsEpisode = rhs.episodeNumber?.intValue ?? Int.max
        if lhsEpisode != rhsEpisode {
            return lhsEpisode < rhsEpisode
        }

        let lhsPubDate = lhs.pubDate ?? .distantPast
        let rhsPubDate = rhs.pubDate ?? .distantPast
        if lhsPubDate != rhsPubDate {
            return lhsPubDate < rhsPubDate
        }

        let lhsDateAdded = lhs.dateAdded ?? .distantPast
        let rhsDateAdded = rhs.dateAdded ?? .distantPast
        if lhsDateAdded != rhsDateAdded {
            return lhsDateAdded < rhsDateAdded
        }

        return stableIdentifier(for: lhs) < stableIdentifier(for: rhs)
    }

    static func episodicDisplayPrecedes(_ lhs: Episode, _ rhs: Episode) -> Bool {
        let lhsPubDate = lhs.pubDate ?? .distantPast
        let rhsPubDate = rhs.pubDate ?? .distantPast
        if lhsPubDate != rhsPubDate {
            return lhsPubDate > rhsPubDate
        }

        let lhsDateAdded = lhs.dateAdded ?? .distantPast
        let rhsDateAdded = rhs.dateAdded ?? .distantPast
        if lhsDateAdded != rhsDateAdded {
            return lhsDateAdded > rhsDateAdded
        }

        return stableIdentifier(for: lhs) < stableIdentifier(for: rhs)
    }

    private static func stableIdentifier(for episode: Episode) -> String {
        if let id = episode.id?.uuidString {
            return id
        }
        return episode.objectID.uriRepresentation().absoluteString
    }
}
