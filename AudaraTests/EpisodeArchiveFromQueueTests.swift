import XCTest
import CoreData
@testable import Audara

/// Covers the "Remove" swipe action introduced for the Watch, which archives an episode
/// from the user's queue surfaces without marking it played.
///
/// The behaviour under test is deliberately distinct from Mark Played:
/// archiving preserves both `isPlayed == false` and the listening position, and is
/// reversible by marking the episode unplayed.
@MainActor
final class EpisodeArchiveFromQueueTests: XCTestCase {

    // MARK: - Archive semantics

    func testArchiveFromOnDeck_SetsFlagWithoutMarkingPlayed() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext
        let service = PodcastService(persistenceController: controller)

        let episode = makeEpisode(in: context, currentTime: 137.5)
        try context.save()

        try service.archiveFromOnDeck(episode)

        XCTAssertTrue(episode.isArchivedFromOnDeck)
        XCTAssertFalse(episode.isPlayed, "Remove must not mark the episode played")
        XCTAssertNil(episode.playedDate)
    }

    func testArchiveFromOnDeck_PreservesListeningPosition() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext
        let service = PodcastService(persistenceController: controller)

        let episode = makeEpisode(in: context, currentTime: 137.5)
        try context.save()

        try service.archiveFromOnDeck(episode)

        XCTAssertEqual(episode.currentTime, 137.5, accuracy: 0.001,
                       "Remove must preserve position so playback can resume if restored")
    }

    // MARK: - Reversibility

    func testMarkAsUnplayed_ClearsArchiveFlag() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext
        let service = PodcastService(persistenceController: controller)

        let episode = makeEpisode(in: context, currentTime: 42)
        try context.save()

        try service.archiveFromOnDeck(episode)
        XCTAssertTrue(episode.isArchivedFromOnDeck)

        try service.markAsUnplayed(episode)

        XCTAssertFalse(episode.isArchivedFromOnDeck,
                       "Marking unplayed must restore a removed episode to the queues")
    }

    // MARK: - Continue Listening follows Remove

    func testRemovedEpisode_LeavesContinueListening() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext
        let service = PodcastService(persistenceController: controller)

        let episode = makeEpisode(in: context, currentTime: 120)
        episode.playedDate = Date()
        try context.save()
        XCTAssertTrue(try HomeFeedPolicy.continueListeningObjectIDs(in: context).contains(episode.objectID))

        try service.archiveFromOnDeck(episode)

        XCTAssertFalse(try HomeFeedPolicy.continueListeningObjectIDs(in: context).contains(episode.objectID),
                       "Removing from On Deck must also remove from Continue Listening")
    }

    func testContinueListeningRemove_ArchivesAndStaysGoneWhenPositionIsWrittenBack() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext
        let home = HomeViewModel(viewContext: context, persistenceController: controller)

        let episode = makeEpisode(in: context, currentTime: 120)
        episode.playedDate = Date()
        try context.save()

        home.removeFromContinueListening(episode)

        XCTAssertTrue(episode.isArchivedFromOnDeck, "Remove hides the episode from On Deck too")
        XCTAssertEqual(episode.currentTime, 120, accuracy: 0.001, "Remove keeps the listening position")

        // The player or position sync saving the position again must not bring it back.
        episode.currentTime = 125
        try context.save()
        XCTAssertFalse(try HomeFeedPolicy.continueListeningObjectIDs(in: context).contains(episode.objectID))
    }

    // MARK: - Contrast with Mark Played

    func testMarkAsPlayed_DoesNotSetArchiveFlag() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext
        let service = PodcastService(persistenceController: controller)

        let episode = makeEpisode(in: context, currentTime: 90)
        try context.save()

        try service.markAsPlayed(episode)

        XCTAssertTrue(episode.isPlayed)
        XCTAssertFalse(episode.isArchivedFromOnDeck,
                       "Played and Removed are independent states")
        XCTAssertEqual(episode.currentTime, 0, accuracy: 0.001)
    }

    // MARK: - Manual playlist filtering

    func testExpandedWatchPlaylistEpisodes_ExcludesArchivedEpisode() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext

        let playlist = Playlist(context: context)
        playlist.id = UUID()
        playlist.title = "Manual"
        playlist.createdAt = Date()
        playlist.updatedAt = Date()

        let kept = makeEpisode(in: context, currentTime: 10)
        let removed = makeEpisode(in: context, currentTime: 10)
        removed.isArchivedFromOnDeck = true

        _ = makeItem(in: context, playlist: playlist, episode: kept, sortOrder: 0)
        _ = makeItem(in: context, playlist: playlist, episode: removed, sortOrder: 1)
        try context.save()

        let resolved = playlist.expandedWatchPlaylistEpisodes()
        let resolvedIDs = Set(resolved.compactMap(\.id))

        XCTAssertTrue(resolvedIDs.contains(kept.id!))
        XCTAssertFalse(resolvedIDs.contains(removed.id!),
                       "An archived episode must not appear in a Watch-synced manual playlist")
    }

    // MARK: - Smart playlist resolution

    /// Regression: Home resolves the On Deck definition directly (rather than through
    /// `SmartPlaylistSystemKey.resolveEpisodes`) so it can apply the played-grace
    /// window. Before `excludeArchivedFromOnDeck` existed, that bypassed the archive
    /// filter entirely — the Remove swipe archived the episode and the very next
    /// resolve fetched it straight back into the list.
    func testResolve_ExcludesArchivedEpisode_WhenOptedIn() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext

        let kept = makeEpisode(in: context, currentTime: 10)
        let removed = makeEpisode(in: context, currentTime: 10)
        removed.isArchivedFromOnDeck = true
        try context.save()

        let definition = SmartPlaylistDefinition(
            rules: [.init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.inProgress))],
            limit: 50
        )

        let resolved = try SmartPlaylistResolver.resolve(
            definition,
            in: context,
            excludeArchivedFromOnDeck: true
        )
        let resolvedIDs = Set(resolved.compactMap(\.id))

        XCTAssertTrue(resolvedIDs.contains(kept.id!))
        XCTAssertFalse(resolvedIDs.contains(removed.id!),
                       "An archived episode must not be re-fetched into On Deck")
    }

    /// The exclusion is opt-in: dismissing an episode from On Deck must not silently
    /// hide it from a user-authored smart playlist whose rules still match it.
    func testResolve_IncludesArchivedEpisode_ByDefault() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext

        let removed = makeEpisode(in: context, currentTime: 10)
        removed.isArchivedFromOnDeck = true
        try context.save()

        let definition = SmartPlaylistDefinition(
            rules: [.init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.inProgress))],
            limit: 50
        )

        let resolved = try SmartPlaylistResolver.resolve(definition, in: context)

        XCTAssertTrue(Set(resolved.compactMap(\.id)).contains(removed.id!),
                      "Archiving from On Deck must not hide the episode from other smart playlists")
    }

    // MARK: - Watch sync eligibility

    /// Regression: `isEpisodeEligibleForWatchSync` checked Continue Listening
    /// (started, unfinished, recent) without consulting the archive flag, while every
    /// payload sent to the Watch filtered archived episodes out. A partly-played
    /// episode dismissed with the Remove swipe therefore stayed "eligible" on the
    /// phone: the transfer queue kept re-sending a file that the very next
    /// authoritative library push told the Watch to prune. The user-visible symptom
    /// was a removed episode reappearing on the Watch.
    func testIsEligibleForWatchSync_ExcludesArchivedEpisode() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.viewContext

        // Both episodes satisfy the Continue Listening branch: started, unfinished,
        // and never marked played — so only the archive flag separates them.
        let kept = makeEpisode(in: context, currentTime: 10)
        let removed = makeEpisode(in: context, currentTime: 10)
        removed.isArchivedFromOnDeck = true
        try context.save()

        XCTAssertTrue(
            WatchSyncCoordinator.isEpisodeEligibleForWatchSync(kept, in: context),
            "A started, unfinished episode should still be eligible for Watch sync"
        )
        XCTAssertFalse(
            WatchSyncCoordinator.isEpisodeEligibleForWatchSync(removed, in: context),
            "An episode dismissed via Remove must not stay eligible for Watch sync"
        )
    }

    // MARK: - Helpers

    /// Episodes need a playable URL to satisfy `isPlayable`, which the watch-playlist
    /// expansion filters on before the archive check.
    private func makeEpisode(in context: NSManagedObjectContext, currentTime: Double) -> Episode {
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.title = "Podcast"
        podcast.feedURL = "https://example.com/\(UUID().uuidString).xml"
        podcast.subscribed = Date()

        let episode = Episode(context: context)
        episode.id = UUID()
        episode.guid = UUID().uuidString
        episode.title = "Episode"
        episode.pubDate = Date()
        episode.dateAdded = Date()
        episode.duration = 600
        episode.enclosureURL = "https://example.com/\(UUID().uuidString).mp3"
        episode.currentTime = currentTime
        episode.isPlayed = false
        episode.isArchivedFromOnDeck = false
        episode.podcast = podcast
        return episode
    }

    private func makeItem(
        in context: NSManagedObjectContext,
        playlist: Playlist,
        episode: Episode,
        sortOrder: Int32
    ) -> PlaylistItem {
        let item = PlaylistItem(context: context)
        item.id = UUID()
        item.playlist = playlist
        item.episode = episode
        item.sortOrder = sortOrder
        item.addedAt = Date()
        return item
    }
}
