//
//  PinePodsMatching.swift
//  Audara
//
//  Matching Audara's own library to a PinePods account, and the link rows that record it.
//  Shows match by feed URL; episodes match by exact audio URL, falling back to title plus
//  publication day (PinePods exposes no GUID). Links are pure device-local sync state.
//

import CoreData
import Foundation

// MARK: - Normalisation (pure)

enum PinePodsNormalizer {
    /// Feed identity: scheme ignored (http equals https), host lowercased, default ports and
    /// trailing slashes dropped, fragment ignored. Path and query keep their case.
    static func feedKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed), let host = components.host?.lowercased() else {
            return trimmed.lowercased()
        }
        components.fragment = nil
        var key = host
        if let port = components.port, ![80, 443].contains(port) { key += ":\(port)" }
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        key += path
        if let query = components.percentEncodedQuery, !query.isEmpty { key += "?" + query }
        return key
    }

    /// Titles compare ignoring case, diacritics, curly quotes and repeated spaces.
    static func titleKey(_ raw: String?) -> String {
        guard let raw else { return "" }
        let straightened = raw
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
        let folded = straightened.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Publication day in UTC, as PinePods stores it.
    static func dayKey(_ date: Date?) -> String {
        guard let date else { return "" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

// MARK: - Show matching (pure)

enum PinePodsShowMatcher {
    struct LocalShow: Equatable {
        let id: NSManagedObjectID
        let feedURL: String
    }

    /// Local show ID to server show ID, for every server show whose feed a local show subscribes to.
    static func match(remote: [PinePodsPodcast], local: [LocalShow]) -> [NSManagedObjectID: Int64] {
        var byFeed: [String: NSManagedObjectID] = [:]
        for show in local { byFeed[PinePodsNormalizer.feedKey(show.feedURL)] = show.id }
        var result: [NSManagedObjectID: Int64] = [:]
        for show in remote {
            guard let feed = show.feedURL, let localID = byFeed[PinePodsNormalizer.feedKey(feed)] else { continue }
            result[localID] = show.podcastID
        }
        return result
    }
}

// MARK: - Episode matching

/// Finds the local episode for a server episode among a set of candidates.
struct PinePodsEpisodeIndex {
    private var byURL: [String: Episode] = [:]
    private var byTitleDay: [String: Episode] = [:]
    private var ambiguousTitleDay: Set<String> = []

    init(episodes: [Episode]) {
        for episode in episodes {
            byURL[episode.enclosureURL ?? ""] = episode
            let key = Self.titleDayKey(title: episode.title, date: episode.pubDate)
            if byTitleDay[key] != nil { ambiguousTitleDay.insert(key) } else { byTitleDay[key] = episode }
        }
    }

    static func titleDayKey(title: String?, date: Date?) -> String {
        PinePodsNormalizer.titleKey(title) + "|" + PinePodsNormalizer.dayKey(date)
    }

    func match(_ record: PinePodsEpisodeRecord) -> Episode? {
        if let url = record.audioURL, let episode = byURL[url] { return episode }
        // A title/day collision between two local episodes is not a safe match.
        guard record.title != nil, record.pubDate != nil else { return nil }
        let key = Self.titleDayKey(title: record.title, date: record.pubDate)
        return ambiguousTitleDay.contains(key) ? nil : byTitleDay[key]
    }
}

// MARK: - Link rows

/// Reads and writes the `PinePods*Link` rows. Main-actor, on the view context.
@MainActor
struct PinePodsLinkRepository {
    let context: NSManagedObjectContext

    func podcastLinks(connectionID: String) -> [PinePodsPodcastLink] {
        let request = PinePodsPodcastLink.fetchRequest()
        request.predicate = NSPredicate(format: "connectionID == %@", connectionID)
        return (try? context.fetch(request)) ?? []
    }

    func matchedShowCount(connectionID: String) -> Int {
        let request = PinePodsPodcastLink.fetchRequest()
        request.predicate = NSPredicate(format: "connectionID == %@ AND podcast != nil", connectionID)
        return (try? context.count(for: request)) ?? 0
    }

    /// Links the local shows to their server shows and drops links whose show is gone from
    /// the server (or no longer matches). Returns the number of matched shows.
    @discardableResult
    func applyShowMatches(_ matches: [NSManagedObjectID: Int64], connectionID: String) -> Int {
        var linked = Set<NSManagedObjectID>()
        for link in podcastLinks(connectionID: connectionID) {
            guard let podcast = link.podcast, let remoteID = matches[podcast.objectID] else {
                context.delete(link)
                continue
            }
            if link.remotePodcastID != remoteID {
                link.remotePodcastID = remoteID
                link.lastFullSyncAt = nil
            }
            linked.insert(podcast.objectID)
        }
        for (localID, remoteID) in matches where !linked.contains(localID) {
            guard let podcast = try? context.existingObject(with: localID) as? Podcast else { continue }
            if let stale = podcast.pinepodsLink { context.delete(stale) }
            let link = PinePodsPodcastLink(context: context)
            link.connectionID = connectionID
            link.remotePodcastID = remoteID
            link.podcast = podcast
        }
        return matches.count
    }

    func linkedEpisodes(_ podcast: Podcast) -> [Episode] {
        let request = Episode.fetchRequest()
        request.predicate = NSPredicate(format: "podcast == %@", podcast)
        return (try? context.fetch(request)) ?? []
    }

    /// Episodes of linked shows with these exact audio URLs.
    func episodes(audioURLs: [String], connectionID: String) -> [Episode] {
        guard !audioURLs.isEmpty else { return [] }
        let request = Episode.fetchRequest()
        request.predicate = NSPredicate(format: "enclosureURL IN %@ AND podcast.pinepodsLink.connectionID == %@",
                                        audioURLs, connectionID)
        return (try? context.fetch(request)) ?? []
    }

    /// Episodes of linked shows whose title matches (case and accents ignored); a narrow
    /// fallback for records whose audio URL differs from the feed's.
    func episodes(titled title: String, connectionID: String) -> [Episode] {
        let request = Episode.fetchRequest()
        request.predicate = NSPredicate(format: "title ==[cd] %@ AND podcast.pinepodsLink.connectionID == %@",
                                        title, connectionID)
        return (try? context.fetch(request)) ?? []
    }

    /// The episode's link, created empty when missing (`remoteEpisodeID` 0 means unresolved).
    func episodeLink(for episode: Episode, connectionID: String) -> PinePodsEpisodeLink {
        if let existing = episode.pinepodsLink {
            if existing.connectionID != connectionID { existing.connectionID = connectionID }
            return existing
        }
        let link = PinePodsEpisodeLink(context: context)
        link.connectionID = connectionID
        link.episode = episode
        return link
    }

    func pendingCount(connectionID: String) -> Int {
        let request = PinePodsEpisodeLink.fetchRequest()
        // Unresolved links (no server episode yet) wait quietly; they are not "pending changes".
        request.predicate = NSPredicate(format: "connectionID == %@ AND needsPush == YES AND remoteEpisodeID != 0", connectionID)
        return (try? context.count(for: request)) ?? 0
    }

    /// Sign-out and server change: links are pure sync state and are deleted outright.
    func deleteAllLinks(exceptConnectionID keep: String? = nil) {
        for entity in ["PinePodsEpisodeLink", "PinePodsPodcastLink"] {
            let request = NSFetchRequest<NSManagedObject>(entityName: entity)
            if let keep { request.predicate = NSPredicate(format: "connectionID != %@", keep) }
            for object in (try? context.fetch(request)) ?? [] { context.delete(object) }
        }
    }

    /// Reconnecting to the same server and user keeps pending work.
    func restamp(from oldID: String, to newID: String) {
        for entity in ["PinePodsEpisodeLink", "PinePodsPodcastLink"] {
            let request = NSFetchRequest<NSManagedObject>(entityName: entity)
            request.predicate = NSPredicate(format: "connectionID == %@", oldID)
            for object in (try? context.fetch(request)) ?? [] { object.setValue(newID, forKey: "connectionID") }
        }
    }
}
