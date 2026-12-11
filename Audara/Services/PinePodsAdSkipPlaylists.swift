//
//  PinePodsAdSkipPlaylists.swift
//  Audara
//
//  Which playlists "Skip Ads" covers: stable identifiers, the list shown in pickers, how a
//  playlist's first episodes are read, and the status summary in Settings › PinePods.
//
//  The choices live in UserDefaults (the PinePods link is per device, so its choices are too);
//  nothing here touches the Core Data model.
//

import CoreData
import Foundation

/// A playlist as offered in the "Skip Ads" pickers.
struct PinePodsPlaylistChoice: Equatable, Identifiable {
    /// `PinePodsPlaylistLookup.identifier(for:)`.
    let id: String
    let title: String
    /// App-seeded lists (On Deck, New Episodes, ...).
    let isBuiltIn: Bool
}

/// Counts across the episodes "Skip Ads" covers right now.
struct PinePodsCoverageStatus: Equatable {
    var ready = 0
    var checking = 0
    var failed = 0

    var isEmpty: Bool { ready == 0 && checking == 0 && failed == 0 }

    /// "12 ready · 3 checking · 1 couldn't be checked"; zero parts are left out.
    var summary: String {
        var parts: [String] = []
        if ready > 0 { parts.append("\(ready) ready") }
        if checking > 0 { parts.append("\(checking) checking") }
        if failed > 0 { parts.append("\(failed) couldn't be checked") }
        return parts.isEmpty ? "Nothing yet" : parts.joined(separator: " · ")
    }
}

@MainActor
enum PinePodsPlaylistLookup {
    static let systemPrefix = "system:"
    static let playlistPrefix = "playlist:"

    /// An identifier that survives relaunch: the system key for built-in lists (their rows may be
    /// re-seeded), the playlist's own id for every other list.
    static func identifier(for playlist: Playlist) -> String? {
        if playlist.isSystemPlaylist, let key = playlist.systemKey { return systemPrefix + key }
        guard let id = playlist.id else { return nil }
        return playlistPrefix + id.uuidString
    }

    static func systemKey(from identifier: String) -> SmartPlaylistSystemKey? {
        guard identifier.hasPrefix(systemPrefix) else { return nil }
        return SmartPlaylistSystemKey(rawValue: String(identifier.dropFirst(systemPrefix.count)))
    }

    /// Built-in lists can't be deleted, and they may not be seeded yet right after launch, so a
    /// missing row never drops their identifier.
    static func isBuiltIn(_ identifier: String) -> Bool { identifier.hasPrefix(systemPrefix) }

    /// All playlists, built-in first (in their usual order), then the rest by title.
    static func choices(in context: NSManagedObjectContext) -> [PinePodsPlaylistChoice] {
        let playlists = (try? context.fetch(Playlist.fetchRequest())) ?? []
        let order = SmartPlaylistSystemKey.allCases
        let all = playlists.compactMap { playlist -> (choice: PinePodsPlaylistChoice, rank: Int)? in
            guard let id = identifier(for: playlist) else { return nil }
            let rank = systemKey(from: id).flatMap { order.firstIndex(of: $0) } ?? Int.max
            return (PinePodsPlaylistChoice(id: id, title: playlist.displayTitle, isBuiltIn: playlist.isSystemPlaylist), rank)
        }
        return all.sorted {
            if $0.choice.isBuiltIn != $1.choice.isBuiltIn { return $0.choice.isBuiltIn }
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            return $0.choice.title.localizedCaseInsensitiveCompare($1.choice.title) == .orderedAscending
        }.map(\.choice)
    }

    /// The playlist's unplayed episodes in the order the playlist shows them, or nil when the
    /// playlist no longer exists. Built-in lists answer an empty list when they are not seeded yet.
    static func episodes(for identifier: String, limit: Int, in context: NSManagedObjectContext) -> [Episode]? {
        if let key = systemKey(from: identifier) {
            return key.resolveEpisodes(in: context, maxLimit: max(limit, 50), caller: .readiness).filter { !$0.isPlayed }
        }
        if isBuiltIn(identifier) { return nil }   // a system key this version does not know
        guard identifier.hasPrefix(playlistPrefix),
              let id = UUID(uuidString: String(identifier.dropFirst(playlistPrefix.count))) else { return nil }
        let request: NSFetchRequest<Playlist> = Playlist.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        // A failed read is not "deleted": answer an empty list so the choice is kept.
        guard let fetched = try? context.fetch(request) else { return [] }
        guard let playlist = fetched.first else { return nil }
        var seen = Set<NSManagedObjectID>()
        let episodes: [Episode]
        if playlist.isSmartPlaylist {
            episodes = playlist.resolvedSmartEpisodes(maxLimit: limit, caller: .readiness)
        } else {
            episodes = playlist.orderedItems.flatMap { $0.expandedWatchPlaylistEpisodes(includeCompleted: false) }
        }
        return episodes.filter { !$0.isPlayed && seen.insert($0.objectID).inserted }
    }
}
