//
//  PodcastFeedFetcher.swift
//  Audara
//
//  RSS/Atom feed fetching and episode parsing service
//  TASK-203: Feed Parsing Implementation
//

import Foundation
import CoreData
import UIKit
import FeedKit

/// Service for fetching and parsing podcast RSS/Atom feeds
final class PodcastFeedFetcher: @unchecked Sendable {

    // MARK: - Dependencies

    private let context: NSManagedObjectContext
    private struct FeedRequestContext {
        let podcastID: NSManagedObjectID
        let displayTitle: String
        let feedURL: URL
        let etag: String?
        let lastModified: String?
    }

    // MARK: - Initialization

    init(context: NSManagedObjectContext) {
        self.context = context
    }

    // MARK: - Public Methods

    /// Fetch and parse a podcast feed, updating podcast metadata and creating episodes
    /// - Parameter podcast: The podcast to fetch the feed for
    /// - Returns: FeedResult with counts of new, updated, and skipped episodes
    /// - Throws: FeedFetchError if fetching or parsing fails
    func fetchAndParse(podcast: Podcast) async throws -> FeedResult {
        try await fetchAndParse(podcastObjectID: podcast.objectID)
    }

    /// Fetch and parse by object ID so callers can use background contexts safely.
    func fetchAndParse(podcastObjectID: NSManagedObjectID) async throws -> FeedResult {
        let context = self.context
        let requestContext = try await context.perform {
            // Use object(with:) instead of existingObject(with:) so unsaved (temporary-ID)
            // podcasts created during subscribe work correctly.
            guard let podcast = context.object(with: podcastObjectID) as? Podcast,
                  let feedURLString = podcast.feedURL,
                  let feedURL = URL(string: feedURLString) else {
                throw FeedFetchError.invalidURL
            }
            return FeedRequestContext(
                podcastID: podcastObjectID,
                displayTitle: podcast.title ?? feedURLString,
                feedURL: feedURL,
                etag: podcast.lastEtag,
                lastModified: podcast.lastModified
            )
        }

        #if DEBUG
        print("📡 Fetching feed: \(requestContext.displayTitle)")
        #endif

        var request = URLRequest(url: requestContext.feedURL)
        request.timeoutInterval = 30

        if let etag = requestContext.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = requestContext.lastModified {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw FeedFetchError.invalidResponse
        }

        if httpResponse.statusCode == 304 {
            #if DEBUG
            print("✓ Feed not modified (304)")
            #endif
            try await context.perform {
                guard let podcast = context.object(with: requestContext.podcastID) as? Podcast else {
                    return
                }
                podcast.lastRefresh = Date()
                try context.save()
            }
            await downloadArtwork(for: requestContext.podcastID)
            return FeedResult(new: 0, updated: 0, skipped: 0)
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw FeedFetchError.httpError(httpResponse.statusCode)
        }

        let feed = try await Task.detached(priority: .userInitiated) {
            // FeedKit uses Bool.init(_:) (LosslessStringConvertible) which only accepts
            // "true"/"false" exactly. Some feeds (e.g. Flightcast) emit isPermaLink="True"
            // with a capital T, causing a DecodingError. Normalise before parsing.
            return try Self.parseFeed(data)
        }.value

        let result = try await context.perform {
            guard let podcast = context.object(with: requestContext.podcastID) as? Podcast else {
                throw FeedFetchError.invalidURL
            }

            if let etag = httpResponse.value(forHTTPHeaderField: "ETag") {
                podcast.lastEtag = etag
            }
            if let lastModified = httpResponse.value(forHTTPHeaderField: "Last-Modified") {
                podcast.lastModified = lastModified
            }

            let processed = self.processFeed(feed, for: podcast)
            podcast.lastRefresh = Date()
            try context.save()
            return processed
        }

        await downloadArtwork(for: requestContext.podcastID)
        #if DEBUG
        print("✅ Fetched \(requestContext.displayTitle): \(result.summary)")
        #endif
        return result
    }

    /// Download and store podcast artwork, downsampled to 300×300
    func downloadArtwork(for podcast: Podcast) async {
        await downloadArtwork(for: podcast.objectID)
    }

    /// Download artwork by object ID so this operation works across background contexts.
    func downloadArtwork(for podcastObjectID: NSManagedObjectID) async {
        let context = self.context
        let artworkRequest: (url: URL, title: String)?
        do {
            artworkRequest = try await context.perform {
                guard let podcast = try context.existingObject(with: podcastObjectID) as? Podcast,
                      podcast.artworkData == nil,
                      let normalizedURLString = Self.normalizedArtworkURLString(podcast.artworkURL),
                      let url = URL(string: normalizedURLString) else {
                    return nil
                }
                // Persist normalized value so future checks don't get stuck on whitespace/invalid variants.
                if podcast.artworkURL != normalizedURLString {
                    podcast.artworkURL = normalizedURLString
                }
                return (url, podcast.title ?? "podcast")
            }
        } catch {
            return
        }

        guard let artworkRequest else {
            return
        }

        do {
            let (data, _) = try await URLSession.shared.data(from: artworkRequest.url)
            guard let original = UIImage(data: data) else { return }

            let targetSize = CGSize(width: 300, height: 300)
            let thumbnail = original.preparingThumbnail(of: targetSize) ?? original

            if let jpegData = thumbnail.jpegData(compressionQuality: 0.8) {
                try await context.perform {
                    guard let podcast = try context.existingObject(with: podcastObjectID) as? Podcast,
                          podcast.artworkData == nil else {
                        return
                    }
                    podcast.artworkData = jpegData
                    try context.save()
                }
                #if DEBUG
                print("🖼️ Downloaded artwork for \(artworkRequest.title) (\(jpegData.count / 1024)KB)")
                #endif
            }
        } catch {
            #if DEBUG
            print("⚠️ Failed to download artwork for \(artworkRequest.title): \(error.localizedDescription)")
            #endif
        }
    }

    // MARK: - Private Methods

    /// Process a feed and create/update episodes
    private func processFeed(_ feed: Feed, for podcast: Podcast) -> FeedResult {
        switch feed {
        case .rss(let rssFeed):
            return processRSSFeed(rssFeed, for: podcast)
        case .atom(let atomFeed):
            return processAtomFeed(atomFeed, for: podcast)
        case .json(let jsonFeed):
            return processJSONFeed(jsonFeed, for: podcast)
        }
    }

    /// Process RSS feed
    private func processRSSFeed(_ rssFeed: RSSFeed, for podcast: Podcast) -> FeedResult {
        // Update podcast metadata
        updatePodcastMetadata(podcast, from: rssFeed)

        // Process episodes
        var newCount = 0
        var updatedCount = 0
        var skippedCount = 0

        guard let items = rssFeed.channel?.items else {
            return FeedResult(new: 0, updated: 0, skipped: 0)
        }

        // Batch-fetch all existing episodes in one query (O(1) lookups instead of O(n) fetches)
        var existingEpisodes = prefetchExistingEpisodes(for: podcast)

        for item in items {
            // Skip items without GUID or enclosure (required for playback)
            guard let guid = item.guid?.text ?? item.link,
                  let _ = item.enclosure else {
                skippedCount += 1
                continue
            }

            // Check if episode already exists
            if let existingEpisode = existingEpisodes[guid] {
                // Update existing episode if content changed
                if updateEpisode(existingEpisode, from: item) {
                    updatedCount += 1
                } else {
                    skippedCount += 1
                }
            } else {
                // Create new episode
                let episode = createEpisode(from: item, guid: guid, podcast: podcast)
                existingEpisodes[guid] = episode
                newCount += 1
            }
        }

        return FeedResult(new: newCount, updated: updatedCount, skipped: skippedCount)
    }

    /// Process Atom feed
    private func processAtomFeed(_ atomFeed: AtomFeed, for podcast: Podcast) -> FeedResult {
        // Update podcast metadata from Atom feed
        if let title = atomFeed.title?.text {
            podcast.title = title
        }
        if let subtitle = atomFeed.subtitle?.text {
            podcast.desc = subtitle
        }
        if let author = atomFeed.authors?.first?.name {
            podcast.author = author
        }
        if Self.normalizedArtworkURLString(podcast.artworkURL) == nil {
            podcast.artworkURL = Self.normalizedArtworkURLString(atomFeed.icon)
                ?? Self.normalizedArtworkURLString(atomFeed.logo)
        }

        // Process episodes
        var newCount = 0
        var updatedCount = 0
        var skippedCount = 0

        guard let entries = atomFeed.entries else {
            return FeedResult(new: 0, updated: 0, skipped: 0)
        }

        // Batch-fetch all existing episodes in one query
        var existingEpisodes = prefetchExistingEpisodes(for: podcast)

        for entry in entries {
            // Find enclosure link
            guard let enclosureLink = entry.links?.first(where: { $0.attributes?.rel == "enclosure" }),
                  let enclosureURL = enclosureLink.attributes?.href,
                  let guid = entry.id else {
                skippedCount += 1
                continue
            }

            // Check if episode already exists
            if let existingEpisode = existingEpisodes[guid] {
                // Update if changed
                if updateAtomEpisode(existingEpisode, from: entry, enclosureURL: enclosureURL) {
                    updatedCount += 1
                } else {
                    skippedCount += 1
                }
            } else {
                // Create new episode from Atom entry
                let episode = createAtomEpisode(from: entry, guid: guid, enclosureURL: enclosureURL, podcast: podcast)
                existingEpisodes[guid] = episode
                newCount += 1
            }
        }

        return FeedResult(new: newCount, updated: updatedCount, skipped: skippedCount)
    }

    /// Process JSON feed
    private func processJSONFeed(_ jsonFeed: JSONFeed, for podcast: Podcast) -> FeedResult {
        // Update podcast metadata from JSON feed
        if let title = jsonFeed.title {
            podcast.title = title
        }
        if let description = jsonFeed.description {
            podcast.desc = description
        }
        if let author = jsonFeed.author?.name {
            podcast.author = author
        }
        if Self.normalizedArtworkURLString(podcast.artworkURL) == nil {
            podcast.artworkURL = Self.normalizedArtworkURLString(jsonFeed.icon)
                ?? Self.normalizedArtworkURLString(jsonFeed.favicon)
        }

        // Process episodes
        var newCount = 0
        var updatedCount = 0
        var skippedCount = 0

        guard let items = jsonFeed.items else {
            return FeedResult(new: 0, updated: 0, skipped: 0)
        }

        // Batch-fetch all existing episodes in one query
        var existingEpisodes = prefetchExistingEpisodes(for: podcast)

        for item in items {
            guard let guid = item.id else {
                skippedCount += 1
                continue
            }

            // Check if episode already exists
            if let existingEpisode = existingEpisodes[guid] {
                if updateJSONEpisode(existingEpisode, from: item) {
                    updatedCount += 1
                } else {
                    skippedCount += 1
                }
            } else {
                let episode = createJSONEpisode(from: item, guid: guid, podcast: podcast)
                existingEpisodes[guid] = episode
                newCount += 1
            }
        }

        return FeedResult(new: newCount, updated: updatedCount, skipped: skippedCount)
    }

    /// Update podcast metadata from RSS feed
    private func updatePodcastMetadata(_ podcast: Podcast, from rssFeed: RSSFeed) {
        guard let channel = rssFeed.channel else { return }

        // Only update if not already set by OPML import
        if podcast.title == nil || podcast.title?.isEmpty == true {
            podcast.title = channel.title
        }

        if podcast.author == nil {
            podcast.author = channel.iTunes?.author ?? channel.managingEditor
        }

        if podcast.desc == nil {
            podcast.desc = channel.iTunes?.subtitle ?? channel.description
        }

        if Self.normalizedArtworkURLString(podcast.artworkURL) == nil {
            podcast.artworkURL = Self.normalizedArtworkURLString(channel.iTunes?.image?.attributes?.href)
                ?? Self.normalizedArtworkURLString(channel.image?.url)
        }

        if podcast.language == nil {
            podcast.language = channel.language
        }

        if podcast.category == nil {
            podcast.category = channel.iTunes?.categories?.first?.attributes?.text
        }

        if let showType = normalizedShowType(channel.iTunes?.type),
           podcast.showType != showType {
            podcast.showType = showType
        }
    }

    /// Create a new episode from RSS item
    @discardableResult
    private func createEpisode(from item: RSSFeedItem, guid: String, podcast: Podcast) -> Episode {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.guid = guid
        episode.title = item.title
        episode.desc = item.iTunes?.subtitle ?? item.description
        episode.pubDate = item.pubDate
        episode.enclosureURL = item.enclosure?.attributes?.url
        episode.enclosureType = item.enclosure?.attributes?.type

        if let length = item.enclosure?.attributes?.length {
            episode.enclosureLength = length
        }

        // Duration is already a TimeInterval in FeedKit 10.x
        episode.duration = item.iTunes?.duration ?? 0
        episode.artworkURL = item.iTunes?.image?.attributes?.href
        episode.seasonNumber = parseSeasonNumber(item.iTunes?.season).map { NSNumber(value: $0) }
        episode.episodeNumber = parseEpisodeNumber(item.iTunes?.episode).map { NSNumber(value: $0) }
        // Only mark recent episodes as new to avoid flooding the New Episodes section
        let sevenDaysAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date.distantPast
        episode.isNew = (episode.pubDate ?? .distantPast) > sevenDaysAgo
        episode.isPlayed = false
        episode.isFavorite = false
        episode.currentTime = 0
        episode.dateAdded = Date()
        episode.podcast = podcast
        return episode
    }

    /// Create a new episode from Atom entry
    @discardableResult
    private func createAtomEpisode(from entry: AtomFeedEntry, guid: String, enclosureURL: String, podcast: Podcast) -> Episode {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.guid = guid
        episode.title = entry.title
        episode.desc = entry.summary?.text ?? entry.content?.text
        episode.pubDate = entry.published ?? entry.updated
        episode.enclosureURL = enclosureURL
        let sevenDaysAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date.distantPast
        episode.isNew = (episode.pubDate ?? .distantPast) > sevenDaysAgo
        episode.isPlayed = false
        episode.isFavorite = false
        episode.currentTime = 0
        episode.dateAdded = Date()
        episode.podcast = podcast
        return episode
    }

    /// Create a new episode from JSON item
    @discardableResult
    private func createJSONEpisode(from item: JSONFeedItem, guid: String, podcast: Podcast) -> Episode {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.guid = guid
        episode.title = item.title
        episode.desc = item.summary ?? item.contentText
        episode.pubDate = item.datePublished
        episode.enclosureURL = item.attachments?.first?.url
        episode.enclosureType = item.attachments?.first?.mimeType

        if let sizeInBytes = item.attachments?.first?.sizeInBytes {
            episode.enclosureLength = Int64(sizeInBytes)
        }

        if let durationInSeconds = item.attachments?.first?.durationInSeconds {
            episode.duration = Double(durationInSeconds)
        }

        let sevenDaysAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date.distantPast
        episode.isNew = (episode.pubDate ?? .distantPast) > sevenDaysAgo
        episode.isPlayed = false
        episode.isFavorite = false
        episode.currentTime = 0
        episode.dateAdded = Date()
        episode.podcast = podcast
        return episode
    }

    /// Update existing episode from RSS item
    /// - Returns: true if episode was updated, false if unchanged
    private func updateEpisode(_ episode: Episode, from item: RSSFeedItem) -> Bool {
        var changed = false
        var downloadMetadataChanged = false

        // Update title if changed
        if let title = item.title, episode.title != title {
            episode.title = title
            changed = true
        }

        // Update description if changed
        let newDesc = item.iTunes?.subtitle ?? item.description
        if let newDesc = newDesc, episode.desc != newDesc {
            episode.desc = newDesc
            changed = true
        }

        // Update artwork if changed
        if let artworkURL = item.iTunes?.image?.attributes?.href, episode.artworkURL != artworkURL {
            episode.artworkURL = artworkURL
            changed = true
        }

        if let enclosureURL = item.enclosure?.attributes?.url, episode.enclosureURL != enclosureURL {
            episode.enclosureURL = enclosureURL
            changed = true
            downloadMetadataChanged = true
        }

        if let enclosureType = item.enclosure?.attributes?.type, episode.enclosureType != enclosureType {
            episode.enclosureType = enclosureType
            changed = true
            downloadMetadataChanged = true
        }

        if let length = item.enclosure?.attributes?.length, episode.enclosureLength != length {
            episode.enclosureLength = length
            changed = true
            downloadMetadataChanged = true
        }

        if let seasonNumber = parseSeasonNumber(item.iTunes?.season) {
            let seasonValue = NSNumber(value: seasonNumber)
            if episode.seasonNumber != seasonValue {
                episode.seasonNumber = seasonValue
                changed = true
            }
        }

        if let episodeNumber = parseEpisodeNumber(item.iTunes?.episode) {
            let episodeValue = NSNumber(value: episodeNumber)
            if episode.episodeNumber != episodeValue {
                episode.episodeNumber = episodeValue
                changed = true
            }
        }

        // Re-evaluate isNew status based on current date
        let sevenDaysAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date.distantPast
        let shouldBeNew = (episode.pubDate ?? .distantPast) > sevenDaysAgo && !episode.isPlayed
        if episode.isNew != shouldBeNew {
            episode.isNew = shouldBeNew
            changed = true
        }

        if downloadMetadataChanged {
            resetDownloadFailureStateIfNeeded(for: episode)
        }

        return changed
    }

    /// Update existing episode from Atom entry
    private func updateAtomEpisode(_ episode: Episode, from entry: AtomFeedEntry, enclosureURL: String) -> Bool {
        var changed = false
        var downloadMetadataChanged = false

        if let title = entry.title, episode.title != title {
            episode.title = title
            changed = true
        }

        let newDesc = entry.summary?.text ?? entry.content?.text
        if let newDesc = newDesc, episode.desc != newDesc {
            episode.desc = newDesc
            changed = true
        }

        if episode.enclosureURL != enclosureURL {
            episode.enclosureURL = enclosureURL
            changed = true
            downloadMetadataChanged = true
        }

        // Re-evaluate isNew status based on current date
        let sevenDaysAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date.distantPast
        let shouldBeNew = (episode.pubDate ?? .distantPast) > sevenDaysAgo && !episode.isPlayed
        if episode.isNew != shouldBeNew {
            episode.isNew = shouldBeNew
            changed = true
        }

        if downloadMetadataChanged {
            resetDownloadFailureStateIfNeeded(for: episode)
        }

        return changed
    }

    /// Update existing episode from JSON item
    private func updateJSONEpisode(_ episode: Episode, from item: JSONFeedItem) -> Bool {
        var changed = false
        var downloadMetadataChanged = false

        if let title = item.title, episode.title != title {
            episode.title = title
            changed = true
        }

        let newDesc = item.summary ?? item.contentText
        if let newDesc = newDesc, episode.desc != newDesc {
            episode.desc = newDesc
            changed = true
        }

        if let enclosureURL = item.attachments?.first?.url, episode.enclosureURL != enclosureURL {
            episode.enclosureURL = enclosureURL
            changed = true
            downloadMetadataChanged = true
        }

        if let enclosureType = item.attachments?.first?.mimeType, episode.enclosureType != enclosureType {
            episode.enclosureType = enclosureType
            changed = true
            downloadMetadataChanged = true
        }

        if let sizeInBytes = item.attachments?.first?.sizeInBytes {
            let resolvedSize = Int64(sizeInBytes)
            if episode.enclosureLength != resolvedSize {
                episode.enclosureLength = resolvedSize
                changed = true
                downloadMetadataChanged = true
            }
        }

        // Re-evaluate isNew status based on current date
        let sevenDaysAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date.distantPast
        let shouldBeNew = (episode.pubDate ?? .distantPast) > sevenDaysAgo && !episode.isPlayed
        if episode.isNew != shouldBeNew {
            episode.isNew = shouldBeNew
            changed = true
        }

        if downloadMetadataChanged {
            resetDownloadFailureStateIfNeeded(for: episode)
        }

        return changed
    }

    private func resetDownloadFailureStateIfNeeded(for episode: Episode) {
        guard let download = episode.download, download.status == "failed" else { return }
        download.retryCount = 0
        download.nextAutoRetryAt = nil
        download.lastError = nil
        download.lastErrorDate = nil
    }

    private func normalizedShowType(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty else {
            return nil
        }

        switch value {
        case "episodic", "serial":
            return value
        default:
            return nil
        }
    }

    /// Clean-ups FeedKit needs, then parse.
    static func parseFeed(_ data: Data) throws -> Feed {
        try Feed(data: normalizeBoolAttributes(in: removingLeadingStylesheets(from: data)))
    }

    /// Title and item count of a parsed RSS feed, for tests (the test target doesn't link FeedKit).
    static func parsedRSSSummaryForTesting(_ data: Data, cleaned: Bool = true) throws -> (title: String?, items: Int) {
        let feed = cleaned ? try parseFeed(data) : try Feed(data: data)
        return (feed.rss?.channel?.title, feed.rss?.channel?.items?.count ?? 0)
    }

    /// FeedKit decides whether a file is RSS or Atom from its first 128 bytes only. Some hosts
    /// (Transistor, e.g. Acquired) put long `<?xml-stylesheet ...?>` lines and comments before
    /// the `<rss>` element, pushing it past that window, so the whole feed was rejected as an
    /// unknown format on every refresh. Remove anything between the XML declaration and the
    /// root element that is a processing instruction or comment; browsers use it, players don't.
    static func removingLeadingStylesheets(from data: Data) -> Data {
        let bytes = [UInt8](data.prefix(64 * 1024))
        let lt = UInt8(ascii: "<")
        var index = 0
        var output: [UInt8] = []
        var changed = false

        func indexOf(_ pattern: [UInt8], from start: Int) -> Int? {
            guard start <= bytes.count - pattern.count else { return nil }
            var i = start
            while i <= bytes.count - pattern.count {
                if Array(bytes[i..<(i + pattern.count)]) == pattern { return i }
                i += 1
            }
            return nil
        }

        while index < bytes.count {
            guard let open = bytes[index...].firstIndex(of: lt) else { return data }
            let rest = bytes[open...]
            if rest.starts(with: Array("<?xml ".utf8)) || rest.starts(with: Array("<?xml?".utf8)) {
                // Keep the XML declaration (it names the encoding).
                guard let close = indexOf(Array("?>".utf8), from: open) else { return data }
                output.append(contentsOf: bytes[index..<(close + 2)])
                index = close + 2
            } else if rest.starts(with: Array("<?".utf8)) {
                guard let close = indexOf(Array("?>".utf8), from: open) else { return data }
                output.append(contentsOf: bytes[index..<open])
                index = close + 2
                changed = true
            } else if rest.starts(with: Array("<!--".utf8)) {
                guard let close = indexOf(Array("-->".utf8), from: open) else { return data }
                output.append(contentsOf: bytes[index..<open])
                index = close + 3
                changed = true
            } else {
                // Root element (or a DOCTYPE): everything from here on is kept as is.
                guard changed else { return data }
                var result = Data(output)
                result.append(data[data.startIndex.advanced(by: open)...])
                return result
            }
        }
        return data
    }

    /// FeedKit decodes bool XML attributes via `Bool.init(_:)` (LosslessStringConvertible),
    /// which only accepts exactly "true"/"false". Feeds may emit "yes"/"no", "True"/"False",
    /// or "1"/"0". Normalise isPermaLink specifically (the only RSS bool attribute) to avoid
    /// a DecodingError crash on non-standard values.
    private static func normalizeBoolAttributes(in data: Data) -> Data {
        guard var xml = String(data: data, encoding: .utf8) else { return data }
        // Map all variants that Bool.init(_:) rejects to "true"/"false"
        let trueValues = ["True", "Yes", "yes", "YES", "1"]
        let falseValues = ["False", "No", "no", "NO", "0"]
        for v in trueValues {
            xml = xml.replacingOccurrences(of: "isPermaLink=\"\(v)\"", with: "isPermaLink=\"true\"")
            xml = xml.replacingOccurrences(of: "isPermaLink='\(v)'", with: "isPermaLink='true'")
        }
        for v in falseValues {
            xml = xml.replacingOccurrences(of: "isPermaLink=\"\(v)\"", with: "isPermaLink=\"false\"")
            xml = xml.replacingOccurrences(of: "isPermaLink='\(v)'", with: "isPermaLink='false'")
        }
        return xml.data(using: .utf8) ?? data
    }

    private static func normalizedArtworkURLString(_ rawValue: String?) -> String? {
        guard let trimmed = rawValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }

        let candidate = trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
        guard URL(string: candidate) != nil else {
            return nil
        }
        return candidate
    }

    private func parseSeasonNumber(_ value: Int?) -> Int16? {
        guard let value = value,
              value >= Int(Int16.min),
              value <= Int(Int16.max) else {
            return nil
        }
        return Int16(value)
    }

    private func parseEpisodeNumber(_ value: String?) -> Int16? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty,
              let parsed = Int(value),
              parsed >= Int(Int16.min),
              parsed <= Int(Int16.max) else {
            return nil
        }
        return Int16(parsed)
    }

    /// Prefetch all existing episodes for a podcast in one query, keyed by GUID
    private func prefetchExistingEpisodes(for podcast: Podcast) -> [String: Episode] {
        let fetchRequest: NSFetchRequest<Episode> = Episode.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "podcast == %@", podcast)
        fetchRequest.sortDescriptors = [NSSortDescriptor(key: "dateAdded", ascending: false)]

        do {
            let episodes = try context.fetch(fetchRequest)
            var dict: [String: Episode] = [:]
            dict.reserveCapacity(episodes.count)
            var duplicateGUIDs: Set<String> = []
            for episode in episodes {
                if let guid = episode.guid {
                    if dict[guid] == nil {
                        dict[guid] = episode
                    } else {
                        duplicateGUIDs.insert(guid)
                    }
                }
            }
            if !duplicateGUIDs.isEmpty {
                #if DEBUG
                print("⚠️ Found \(duplicateGUIDs.count) duplicate episode GUID(s) for podcast: \(podcast.title ?? "Unknown")")
                #endif
            }
            return dict
        } catch {
            #if DEBUG
            print("❌ Failed to prefetch episodes: \(error.localizedDescription)")
            #endif
            return [:]
        }
    }

    /// Find episode by GUID
    private func findEpisode(byGUID guid: String, podcast: Podcast) -> Episode? {
        let fetchRequest: NSFetchRequest<Episode> = Episode.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "guid == %@ AND podcast == %@", guid, podcast)
        fetchRequest.fetchLimit = 1

        do {
            let results = try context.fetch(fetchRequest)
            return results.first
        } catch {
            #if DEBUG
            print("❌ Failed to find episode: \(error.localizedDescription)")
            #endif
            return nil
        }
    }
}

// MARK: - Feed Result

/// Result of feed fetching and parsing operation
struct FeedResult {
    let new: Int
    let updated: Int
    let skipped: Int

    var total: Int {
        new + updated + skipped
    }

    var summary: String {
        "\(new) new, \(updated) updated, \(skipped) skipped"
    }
}

// MARK: - Errors

enum FeedFetchError: LocalizedError {
    case invalidURL
    case invalidResponse
    case httpError(Int)
    case parseError(Error)
    case noEnclosure

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid feed URL"
        case .invalidResponse:
            return "Invalid server response"
        case .httpError(let code):
            return "HTTP error: \(code)"
        case .parseError(let error):
            return "Failed to parse feed: \(error.localizedDescription)"
        case .noEnclosure:
            return "Episode has no audio file"
        }
    }
}
