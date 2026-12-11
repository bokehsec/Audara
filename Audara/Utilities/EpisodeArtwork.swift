//
//  EpisodeArtwork.swift
//  Audara
//
//  The one rule for which artwork an episode shows, shared by rows, Episode
//  Details, Home, the mini and full players and the lock screen:
//
//  - An episode whose own artwork differs from the show's shows its own artwork.
//  - While that loads, or if it fails, the show's artwork shows instead.
//  - An episode without its own artwork shows the show's artwork.
//
//  Show artwork comes from the stored bytes when present, otherwise from the
//  show's artwork link, so a show whose image has not been stored yet still
//  has artwork (this is what rows already did; the player now does it too).
//

import SwiftUI
import UIKit
import CoreData

/// Plain values describing an episode's artwork. Capture it outside view bodies
/// (row snapshots, view models) and render it with `PodcastArtworkThumbnail`.
struct EpisodeArtworkSelection: Equatable, Sendable {
    /// The episode's own artwork link, set only when it differs from the show's.
    var episodeURL: String?
    /// The show's stored artwork bytes, if any.
    var showData: Data?
    /// The show's artwork link, if any.
    var showURL: String?

    static func resolve(
        episodeArtworkURL: String?,
        showArtworkURL: String?,
        showArtworkData: Data?
    ) -> Self {
        let episode = normalizedURLString(episodeArtworkURL)
        let show = normalizedURLString(showArtworkURL)
        var distinctEpisode = episode
        if let episode, let show, isSameArtwork(episode, show) {
            distinctEpisode = nil
        }
        return Self(
            episodeURL: distinctEpisode,
            showData: (showArtworkData?.isEmpty == false) ? showArtworkData : nil,
            showURL: show
        )
    }

    /// Reads the episode and its show. Call from a view model or snapshot capture, never a view body.
    static func resolve(for episode: Episode) -> Self {
        resolve(
            episodeArtworkURL: episode.artworkURL,
            showArtworkURL: episode.podcast?.artworkURL,
            showArtworkData: episode.podcast?.artworkData
        )
    }

    /// Trims, upgrades protocol-relative links (`//host/...`) to https, and drops invalid links.
    static func normalizedURLString(_ rawValue: String?) -> String? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let candidate = trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
        guard URL(string: candidate) != nil else { return nil }
        return candidate
    }

    /// Feeds often repeat the show image on every episode, sometimes over plain http.
    /// Treat links that differ only by http/https or host case as the same image.
    static func isSameArtwork(_ lhs: String, _ rhs: String) -> Bool {
        comparisonKey(lhs) == comparisonKey(rhs)
    }

    private static func comparisonKey(_ value: String) -> String {
        guard var components = URLComponents(string: value) else { return value }
        if components.scheme?.lowercased() == "http" { components.scheme = "https" }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        return components.string ?? value
    }
}

/// Which image a surface should display once loading has settled.
enum EpisodeArtworkDisplay {
    /// The episode's own image wins; the show's image covers loading and failure.
    static func image(episodeImage: UIImage?, showImage: UIImage?) -> UIImage? {
        episodeImage ?? showImage
    }
}

/// Loads player artwork (mini player, full player, lock screen) for a playable,
/// following `EpisodeArtworkSelection`. Images are decoded and their accent colour
/// computed off the main thread, and kept in `ArtworkCache`.
struct PlayerArtworkLoader {
    typealias Fetch = @Sendable (URL) async -> Data?

    /// Cache key for the show (or audiobook) artwork.
    let showKey: String
    let showData: Data?
    let showURL: URL?
    /// The episode's own artwork, only when it differs from the show's.
    let episodeURL: URL?

    @MainActor
    static func forPlayable(_ playable: Playable?) -> PlayerArtworkLoader? {
        guard let playable else { return nil }
        let showKey = PlayerArtworkIdentity.cacheKey(for: playable)
        guard !showKey.isEmpty else { return nil }
        if let episode = playable as? Episode {
            let selection = EpisodeArtworkSelection.resolve(for: episode)
            return PlayerArtworkLoader(
                showKey: showKey,
                showData: selection.showData,
                showURL: selection.showURL.flatMap(URL.init(string:)),
                episodeURL: selection.episodeURL.flatMap(URL.init(string:))
            )
        }
        return PlayerArtworkLoader(showKey: showKey, showData: playable.playableArtwork, showURL: nil, episodeURL: nil)
    }

    static func episodeKey(for url: URL) -> String {
        "episode-artwork:\(url.absoluteString)"
    }

    /// The best image already decoded in memory, without any decoding or network work.
    @MainActor
    func cachedArtwork(fallbackAccent: Color) -> (UIImage, Color)? {
        if let episodeURL,
           let cached = ArtworkCache.shared.cachedImageAndAccentColor(for: Self.episodeKey(for: episodeURL), fallbackAccent: fallbackAccent),
           let image = cached.0 {
            return (image, cached.1)
        }
        if let cached = ArtworkCache.shared.cachedImageAndAccentColor(for: showKey, fallbackAccent: fallbackAccent),
           let image = cached.0 {
            return (image, cached.1)
        }
        return nil
    }

    /// True when the cached image is final (no episode image still to come).
    @MainActor
    func cachedArtworkIsFinal(fallbackAccent: Color) -> Bool {
        if let episodeURL {
            return ArtworkCache.shared.cachedImageAndAccentColor(for: Self.episodeKey(for: episodeURL), fallbackAccent: fallbackAccent)?.0 != nil
        }
        return cachedArtwork(fallbackAccent: fallbackAccent) != nil
    }

    /// Loads the show artwork (stored bytes, else its link) and the episode's own
    /// artwork together. `onUpdate` receives each better image as it becomes
    /// available; an episode image that fails to load leaves the show image in place.
    @MainActor
    func load(
        fallbackAccent: Color = Color(red: 1.0, green: 69 / 255, blue: 0),
        fetch: @escaping Fetch = PlayerArtworkLoader.fetchRemote,
        onUpdate: @MainActor (UIImage, Color) -> Void
    ) async {
        let showKey = showKey
        let showData = showData
        let showURL = showURL
        let episodeURL = episodeURL
        // Both load at once; whichever arrives first shows, but show art never
        // replaces episode art that is already on screen.
        await withTaskGroup(of: (isEpisode: Bool, result: (UIImage?, Color)?).self) { group in
            group.addTask {
                (false, await Self.prepare(key: showKey, data: showData, url: showURL,
                                           fallbackAccent: fallbackAccent, fetch: fetch))
            }
            if let episodeURL {
                group.addTask {
                    (true, await Self.prepare(key: Self.episodeKey(for: episodeURL), data: nil, url: episodeURL,
                                              fallbackAccent: fallbackAccent, fetch: fetch))
                }
            }
            var showingEpisodeArtwork = false
            for await outcome in group {
                guard !Task.isCancelled else { return }
                guard let image = outcome.result?.0, let color = outcome.result?.1 else { continue }
                if outcome.isEpisode {
                    showingEpisodeArtwork = true
                    onUpdate(image, color)
                } else if !showingEpisodeArtwork {
                    onUpdate(image, color)
                }
            }
        }
    }

    private static func prepare(
        key: String,
        data: Data?,
        url: URL?,
        fallbackAccent: Color,
        fetch: Fetch
    ) async -> (UIImage?, Color)? {
        guard !key.isEmpty else { return nil }
        if let cached = await MainActor.run(body: {
            ArtworkCache.shared.cachedImageAndAccentColor(for: key, fallbackAccent: fallbackAccent)
        }), cached.0 != nil {
            return cached
        }
        var bytes = data
        if bytes == nil, let url {
            bytes = await fetch(url)
        }
        guard let bytes, !bytes.isEmpty else { return nil }
        return await ArtworkCache.shared.prepareImageAndAccentColor(for: key, data: bytes, fallbackAccent: fallbackAccent)
    }

    /// Fetches artwork bytes, honouring the failed-link list the row images use.
    @Sendable
    static func fetchRemote(_ url: URL) async -> Data? {
        if await MainActor.run(body: { RemoteImageCache.shared.hasFailed(for: url) }) {
            return nil
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                if let http = response as? HTTPURLResponse, (400...499).contains(http.statusCode) {
                    await MainActor.run { RemoteImageCache.shared.markFailed(url) }
                }
                return nil
            }
            return data
        } catch {
            return nil
        }
    }
}
