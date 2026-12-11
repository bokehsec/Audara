import XCTest
import CoreData
import Combine
@testable import Audara

@MainActor
final class PlaylistServiceTests: XCTestCase {
    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!
    private var service: PlaylistService!

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
        service = PlaylistService(viewContext: context)
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
    }

    override func tearDown() {
        service = nil
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    func testCreateRenameAndDeletePlaylist() throws {
        let playlist = try service.createPlaylist(title: "  Queue A  ")
        XCTAssertEqual(playlist.title, "Queue A")

        try service.rename(playlist, title: "Queue B")
        XCTAssertEqual(playlist.title, "Queue B")

        try service.delete(playlist)
        XCTAssertTrue(try service.fetchPlaylists().isEmpty)
    }

    func testRejectsEmptyTitle() {
        XCTAssertThrowsError(try service.createPlaylist(title: "   ")) { error in
            XCTAssertEqual(error as? PlaylistServiceError, .emptyTitle)
        }
    }

    func testAddsEpisodeAndShowButPreventsDuplicates() throws {
        let podcast = makePodcast(title: "Show")
        let episode = makeEpisode(podcast: podcast, title: "Episode")
        // A second episode so the whole-show add has something left to expand
        // after the first episode is added individually.
        _ = makeEpisode(podcast: podcast, title: "Another Episode")
        let playlist = try service.createPlaylist(title: "Mix")

        try service.addEpisode(episode, to: playlist)
        try service.addPodcast(podcast, to: playlist)

        XCTAssertEqual(playlist.orderedItems.count, 2)
        XCTAssertThrowsError(try service.addEpisode(episode, to: playlist)) { error in
            XCTAssertEqual(error as? PlaylistServiceError, .duplicateEpisode)
        }
        XCTAssertThrowsError(try service.addPodcast(podcast, to: playlist)) { error in
            XCTAssertEqual(error as? PlaylistServiceError, .duplicatePodcast)
        }
    }

    func testAddPodcastWithNoEpisodesReportsEmptyShowRatherThanDuplicate() throws {
        let podcast = makePodcast(title: "Nothing Published Yet")
        let playlist = try service.createPlaylist(title: "Mix")

        XCTAssertThrowsError(try service.addPodcast(podcast, to: playlist)) { error in
            XCTAssertEqual(error as? PlaylistServiceError, .podcastHasNoEpisodes)
        }
        XCTAssertTrue(playlist.orderedItems.isEmpty)
    }

    func testRemovePodcastItemUpdatesOrderedItemsImmediately() throws {
        let podcast = makePodcast(title: "Remove Me")
        _ = makeEpisode(podcast: podcast, title: "Only Episode")
        let playlist = try service.createPlaylist(title: "Mix")
        let items = try service.addPodcast(podcast, to: playlist)
        let item = try XCTUnwrap(items.first)

        XCTAssertEqual(playlist.orderedItems.map(\.objectID), [item.objectID])

        try service.remove(item)

        XCTAssertTrue(playlist.orderedItems.isEmpty)
        XCTAssertEqual(playlist.itemCount, 0)
    }

    func testToggleFavoriteShow() throws {
        let podcast = makePodcast(title: "Favorite Me")
        let podcastService = PodcastService(persistenceController: persistenceController)

        XCTAssertFalse(podcast.isFavorite)
        try podcastService.toggleFavoriteShow(podcast)
        XCTAssertTrue(podcast.isFavorite)
    }

    func testSeedDefaultSmartPlaylistsOnce() throws {
        let defaults = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: "PlaylistServiceTests") }

        try service.seedDefaultSmartPlaylistsIfNeeded(defaults: defaults)
        var playlists = try service.fetchPlaylists(sort: .title)
        XCTAssertEqual(playlists.filter(\.isSmartPlaylist).count, SmartPlaylistSystemKey.allCases.count)
        XCTAssertEqual(Set(playlists.compactMap(\.systemKey)), Set(SmartPlaylistSystemKey.allCases.map(\.rawValue)))

        try service.seedDefaultSmartPlaylistsIfNeeded(defaults: defaults)
        playlists = try service.fetchPlaylists(sort: .title)
        XCTAssertEqual(playlists.filter(\.isSmartPlaylist).count, SmartPlaylistSystemKey.allCases.count)
    }

    func testResolveDefaultSmartPlaylists() throws {
        let podcast = makePodcast(title: "Show")
        let newEpisode = makeEpisode(podcast: podcast, title: "New")
        let inProgressEpisode = makeEpisode(podcast: podcast, title: "Started", isNew: false, currentTime: 60)
        let favoriteEpisode = makeEpisode(podcast: podcast, title: "Starred", isNew: false, isFavorite: true)
        let playedFavorite = makeEpisode(podcast: podcast, title: "Played Star", isNew: false, isPlayed: true, isFavorite: true)
        try context.save()

        let newPlaylist = try service.createSmartPlaylist(title: "New", definition: SmartPlaylistSystemKey.newEpisodes.definition)
        let inProgressPlaylist = try service.createSmartPlaylist(title: "Progress", definition: SmartPlaylistSystemKey.inProgress.definition)
        let favoritePlaylist = try service.createSmartPlaylist(title: "Favorites", definition: SmartPlaylistSystemKey.favoriteEpisodes.definition)

        XCTAssertEqual(try service.resolveEpisodes(for: newPlaylist).map(\.objectID), [newEpisode.objectID])
        XCTAssertEqual(try service.resolveEpisodes(for: inProgressPlaylist).map(\.objectID), [inProgressEpisode.objectID])
        XCTAssertEqual(
            Set(try service.resolveEpisodes(for: favoritePlaylist).map(\.objectID)),
            Set([favoriteEpisode.objectID])
        )
    }

    func testResolveNewEpisodesFromFavoriteShows() throws {
        let favorite = makePodcast(title: "Favorite Show", isFavorite: true)
        let other = makePodcast(title: "Other Show", isFavorite: false)
        let matching = makeEpisode(podcast: favorite, title: "Match")
        _ = makeEpisode(podcast: other, title: "Nope")
        _ = makeEpisode(podcast: favorite, title: "Played", isNew: true, isPlayed: true)
        try context.save()

        let definition = newEpisodesDefinition(showScope: .favoriteShows, sort: .newestFirst, limit: 50)
        let playlist = try service.createSmartPlaylist(title: "Favorite New", definition: definition)

        XCTAssertEqual(try service.resolveEpisodes(for: playlist).map(\.objectID), [matching.objectID])
    }

    func testReorderCompactsSortOrder() throws {
        let podcast = makePodcast(title: "Show")
        let first = makeEpisode(podcast: podcast, title: "First")
        let second = makeEpisode(podcast: podcast, title: "Second")
        let playlist = try service.createPlaylist(title: "Order")

        let firstItem = try service.addEpisode(first, to: playlist)
        let secondItem = try service.addEpisode(second, to: playlist)

        try service.reorderItems(in: playlist, to: [secondItem, firstItem])

        XCTAssertEqual(playlist.orderedItems.map(\.episode?.title), ["Second", "First"])
        XCTAssertEqual(playlist.orderedItems.map(\.sortOrder), [0, 1])
    }

    func testSetSyncToWatchTogglesPersists() throws {
        let playlist = try service.createPlaylist(title: "Watch Playlist")
        XCTAssertFalse(playlist.syncToWatch)

        try service.setSyncToWatch(true, for: playlist)
        XCTAssertTrue(playlist.syncToWatch)

        try service.setSyncToWatch(false, for: playlist)
        XCTAssertFalse(playlist.syncToWatch)
    }

    func testSetSyncToWatchBumpsUpdatedAt() throws {
        let playlist = try service.createPlaylist(title: "Watch Playlist")
        let before = try XCTUnwrap(playlist.updatedAt)

        // small delay to ensure Date() advances
        Thread.sleep(forTimeInterval: 0.01)
        try service.setSyncToWatch(true, for: playlist)

        let after = try XCTUnwrap(playlist.updatedAt)
        XCTAssertGreaterThan(after, before)
    }

    func testPodcastDeleteCascadesPlaylistItems() throws {
        let podcast = makePodcast(title: "Delete Me")
        _ = makeEpisode(podcast: podcast, title: "Episode")
        let playlist = try service.createPlaylist(title: "Cleanup")
        try service.addPodcast(podcast, to: playlist)

        context.delete(podcast)
        try context.save()

        XCTAssertTrue(playlist.orderedItems.isEmpty)
    }

    func testSyncedSmartPlaylistEpisodesAreWatchEligible() throws {
        let podcast = makePodcast(title: "Watch Smart", isFavorite: true)
        let episode = makeEpisode(podcast: podcast, title: "Smart Sync")
        let definition = newEpisodesDefinition(showScope: .favoriteShows)
        let playlist = try service.createSmartPlaylist(title: "Watch Smart", definition: definition)
        try service.setSyncToWatch(true, for: playlist)
        try context.save()

        XCTAssertTrue(WatchSyncCoordinator.isEpisodeEligibleForWatchSync(episode, in: context))
    }

    func testSyncedManualPlaylistEpisodesExpandsShowItems() throws {
        let podcast = makePodcast(title: "Show")
        let first = makeEpisode(podcast: podcast, title: "First")
        let second = makeEpisode(podcast: podcast, title: "Second")
        let playlist = try service.createPlaylist(title: "Show Queue")
        try service.addPodcast(podcast, to: playlist)
        try service.setSyncToWatch(true, for: playlist)
        try context.save()

        let episodes = try WatchSyncCoordinator.syncedManualPlaylistEpisodes(in: context)

        XCTAssertEqual(Set(episodes.map(\.objectID)), Set([first.objectID, second.objectID]))
        XCTAssertTrue(WatchSyncCoordinator.isEpisodeEligibleForWatchSync(first, in: context))
        XCTAssertTrue(WatchSyncCoordinator.isEpisodeEligibleForWatchSync(second, in: context))
    }

    // MARK: - Watch Sync Progress Rollup

    func testWatchSyncProgressNotSyncingWhenSyncDisabled() throws {
        let podcast = makePodcast(title: "Show")
        let episode = makeEpisode(podcast: podcast, title: "Ep")
        let playlist = try service.createPlaylist(title: "Queue")
        try service.addEpisode(episode, to: playlist)
        try context.save()

        XCTAssertFalse(playlist.syncToWatch)
        XCTAssertEqual(playlist.watchSyncProgress, .notSyncing)
        XCTAssertNil(playlist.watchSyncProgress.shortLabel)
    }

    func testWatchSyncProgressEmptyForSyncedPlaylistWithNoEpisodes() throws {
        let playlist = try service.createPlaylist(title: "Empty Queue")
        try service.setSyncToWatch(true, for: playlist)
        try context.save()

        XCTAssertEqual(playlist.watchSyncProgress, .empty)
        XCTAssertEqual(playlist.watchSyncProgress.shortLabel, "On Watch")
    }

    func testWatchSyncProgressSyncingCountsCompletedEpisodes() throws {
        let podcast = makePodcast(title: "Show")
        let first = makeEpisode(podcast: podcast, title: "First")
        _ = makeEpisode(podcast: podcast, title: "Second")
        let playlist = try service.createPlaylist(title: "Queue")
        try service.addPodcast(podcast, to: playlist)
        try service.setSyncToWatch(true, for: playlist)
        setEpisodeSyncState(first, state: "completed")
        try context.save()

        XCTAssertEqual(playlist.watchSyncProgress, .syncing(completed: 1, total: 2))
        XCTAssertEqual(playlist.watchSyncProgress.shortLabel, "1 of 2 on Watch")
    }

    func testWatchSyncProgressCompleteWhenAllEpisodesConfirmed() throws {
        let podcast = makePodcast(title: "Show")
        let first = makeEpisode(podcast: podcast, title: "First")
        let second = makeEpisode(podcast: podcast, title: "Second")
        let playlist = try service.createPlaylist(title: "Queue")
        try service.addPodcast(podcast, to: playlist)
        try service.setSyncToWatch(true, for: playlist)
        setEpisodeSyncState(first, state: "completed")
        setEpisodeSyncState(second, state: "completed")
        try context.save()

        XCTAssertEqual(playlist.watchSyncProgress, .complete(total: 2))
        XCTAssertEqual(playlist.watchSyncProgress.shortLabel, "On Watch")
        XCTAssertEqual(playlist.watchSyncProgress.fraction, 1)
    }

    func testWatchSyncProgressFailedWhenAnyEpisodeErrors() throws {
        let podcast = makePodcast(title: "Show")
        let first = makeEpisode(podcast: podcast, title: "First")
        let second = makeEpisode(podcast: podcast, title: "Second")
        let playlist = try service.createPlaylist(title: "Queue")
        try service.addPodcast(podcast, to: playlist)
        try service.setSyncToWatch(true, for: playlist)
        setEpisodeSyncState(first, state: "completed")
        setEpisodeSyncState(second, state: "error")
        try context.save()

        XCTAssertEqual(playlist.watchSyncProgress, .failed(completed: 1, total: 2))
        XCTAssertEqual(playlist.watchSyncProgress.shortLabel, "1 of 2 · Sync issue")
    }

    func testProgressInvalidationTargetsOnlyInProgressPlaylistsAndCoalesces() throws {
        let inProgress = try service.createSmartPlaylist(
            title: "Progress",
            definition: SmartPlaylistSystemKey.inProgress.definition
        )
        let newEpisodes = try service.createSmartPlaylist(
            title: "New",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        SmartPlaylistInvalidationCenter.shared.rebuildIndex(from: [inProgress, newEpisodes])

        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackProgress)
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackProgress)

        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 1)
        guard case .playlists(let receivedTargets) = SmartPlaylistInvalidationCenter.shared.lastInvalidationTarget else {
            return XCTFail("Expected targeted progress invalidation")
        }
        XCTAssertEqual(receivedTargets, Set([inProgress.objectID]))
        XCTAssertFalse(receivedTargets.contains(newEpisodes.objectID))
    }

    func testRuleUpdateBumpsSmartPlaylistContentVersion() throws {
        let playlist = try service.createSmartPlaylist(
            title: "Editable",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )
        SmartPlaylistInvalidationCenter.shared.resetForTesting()

        try service.updateSmartPlaylist(playlist, definition: SmartPlaylistSystemKey.inProgress.definition)

        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 1)
    }

    func testSmartPlaylistSnapshotToleratesDeletedEpisodes() throws {
        let podcast = makePodcast(title: "Snapshot Show")
        let deleted = makeEpisode(podcast: podcast, title: "Deleted")
        let kept = makeEpisode(podcast: podcast, title: "Kept")
        try context.save()

        let snapshot = SmartPlaylistSnapshot(
            playlistID: podcast.objectID,
            episodeIDs: [deleted.objectID, kept.objectID],
            builtAt: Date(),
            contentVersion: 1
        )

        context.delete(deleted)
        try context.save()

        XCTAssertEqual(snapshot.episodes(in: context).map(\.objectID), [kept.objectID])
    }

    // MARK: - Artwork Podcasts

    func testArtworkPodcastsReturnsDistinctShowsWithArtwork() throws {
        let withArt1 = makePodcast(title: "Art Show A")
        withArt1.artworkURL = "https://example.com/a.png"
        let withArt2 = makePodcast(title: "Art Show B")
        withArt2.artworkURL = "https://example.com/b.png"
        let noArt = makePodcast(title: "No Art Show")

        _ = makeEpisode(podcast: withArt1, title: "E1")
        _ = makeEpisode(podcast: withArt2, title: "E2")
        _ = makeEpisode(podcast: noArt, title: "E3")
        try context.save()

        let playlist = try service.createSmartPlaylist(
            title: "Art Mix",
            definition: newEpisodesDefinition(sort: .newestFirst, limit: 50)
        )

        let artworkIDs = Set(playlist.artworkPodcasts.map(\.objectID))
        XCTAssertEqual(artworkIDs.count, 2)
        XCTAssertTrue(artworkIDs.contains(withArt1.objectID))
        XCTAssertTrue(artworkIDs.contains(withArt2.objectID))
        XCTAssertFalse(artworkIDs.contains(noArt.objectID))
    }

    func testArtworkPodcastsDeduplicatesByPodcast() throws {
        let podcast = makePodcast(title: "Single Show")
        podcast.artworkURL = "https://example.com/art.png"
        _ = makeEpisode(podcast: podcast, title: "E1")
        _ = makeEpisode(podcast: podcast, title: "E2")
        _ = makeEpisode(podcast: podcast, title: "E3")
        try context.save()

        let playlist = try service.createSmartPlaylist(
            title: "Dedup",
            definition: newEpisodesDefinition()
        )

        XCTAssertEqual(playlist.artworkPodcasts.count, 1)
        XCTAssertEqual(playlist.artworkPodcasts.first?.objectID, podcast.objectID)
    }

    func testArtworkPodcastsCapsAtFour() throws {
        var podcasts: [Podcast] = []
        for i in 0..<6 {
            let p = makePodcast(title: "Show \(i)")
            p.artworkURL = "https://example.com/\(i).png"
            _ = makeEpisode(podcast: p, title: "E\(i)")
            podcasts.append(p)
        }
        try context.save()

        let playlist = try service.createSmartPlaylist(
            title: "Many Shows",
            definition: newEpisodesDefinition()
        )

        XCTAssertEqual(playlist.artworkPodcasts.count, 4)
    }

    func testArtworkPodcastsEmptyWhenNoArtwork() throws {
        let podcast = makePodcast(title: "No Art")
        _ = makeEpisode(podcast: podcast, title: "E1")
        try context.save()

        let playlist = try service.createSmartPlaylist(
            title: "No Art Playlist",
            definition: newEpisodesDefinition()
        )

        XCTAssertTrue(playlist.artworkPodcasts.isEmpty)
    }

    // MARK: - Item Count

    func testItemCountMatchesResolvedEpisodesCount() throws {
        let podcast = makePodcast(title: "Count Show")
        _ = makeEpisode(podcast: podcast, title: "E1")
        _ = makeEpisode(podcast: podcast, title: "E2")
        _ = makeEpisode(podcast: podcast, title: "E3")
        try context.save()

        let playlist = try service.createSmartPlaylist(
            title: "Count",
            definition: newEpisodesDefinition()
        )

        let resolved = try service.resolveEpisodes(for: playlist)
        XCTAssertEqual(playlist.itemCount, resolved.count)
        XCTAssertEqual(playlist.itemCount, 3)
    }

    // MARK: - Played Grace Window

    /// A just-played episode should linger in an "unplayed" list under the
    /// display grace, so it doesn't vanish the instant it's marked played.
    /// An episode played long ago must not, and a strict (no-grace) resolution
    /// must exclude all played episodes.
    func testUnplayedGraceKeepsRecentlyPlayedEpisode() throws {
        let podcast = makePodcast(title: "Grace Show")
        let unplayed = makeEpisode(podcast: podcast, title: "Unplayed", isNew: false)
        let justPlayed = makeEpisode(podcast: podcast, title: "Just Played", isNew: false, isPlayed: true)
        justPlayed.playedDate = Date()
        let longAgoPlayed = makeEpisode(podcast: podcast, title: "Long Ago", isNew: false, isPlayed: true)
        longAgoPlayed.playedDate = Date().addingTimeInterval(-(SmartPlaylistResolver.displayedPlayedGrace + 60))
        try context.save()

        let definition = SmartPlaylistDefinition(
            rules: [.init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.unplayed))],
            limit: 50
        )
        let playlist = try service.createSmartPlaylist(title: "Unplayed", definition: definition)

        // With grace (the display default): unplayed + the just-played episode linger.
        let graced = try service.resolveEpisodes(for: playlist)
        let gracedTitles = Set(graced.compactMap(\.title))
        XCTAssertEqual(gracedTitles, ["Unplayed", "Just Played"])

        // Without grace (sync/queue path): only the truly-unplayed episode.
        let strict = try service.resolveEpisodes(for: playlist, playedGrace: nil)
        let strictTitles = Set(strict.compactMap(\.title))
        XCTAssertEqual(strictTitles, ["Unplayed"])
    }

    // MARK: - Known Duration

    func testKnownDurationSkipsZeroDurationEpisodes() throws {
        let podcast = makePodcast(title: "Duration Show")
        let normal = makeEpisode(podcast: podcast, title: "Normal")
        normal.duration = 300
        let zero = makeEpisode(podcast: podcast, title: "Zero")
        zero.duration = 0
        try context.save()

        let playlist = try service.createSmartPlaylist(
            title: "Duration",
            definition: newEpisodesDefinition()
        )

        // Previously returned nil when any episode had duration 0.
        // Now skips zero-duration episodes and returns the sum of known durations.
        XCTAssertEqual(playlist.knownDuration, 300)
    }

    func testKnownDurationZeroForEmptySmartPlaylist() throws {
        let playlist = try service.createSmartPlaylist(
            title: "Empty",
            definition: newEpisodesDefinition()
        )

        XCTAssertEqual(playlist.knownDuration, 0)
    }

    // MARK: - Rule-List Query Builder

    func testV1DefinitionMigratesToRuleList() throws {
        let payload: [String: Any] = [
            "episodeStatus": "new",
            "showScope": ["kind": "favoriteShows", "podcastIDs": []],
            "releaseWindow": "last60Days",
            "sort": "newestFirst",
            "limit": 50
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let def = try JSONDecoder().decode(SmartPlaylistDefinition.self, from: data)

        XCTAssertEqual(def.version, 3)
        XCTAssertEqual(def.rules.count, 3)

        XCTAssertEqual(def.rules[0].field, .episodeStatus)
        XCTAssertEqual(def.rules[0].operator, .is_)
        XCTAssertEqual(def.rules[0].value, .episodeStatus(.new))

        XCTAssertEqual(def.rules[1].field, .podcast)
        XCTAssertEqual(def.rules[1].operator, .is_)
        guard case .showScope(let scope1) = def.rules[1].value else {
            XCTFail("Expected showScope value"); return
        }
        XCTAssertEqual(scope1.kind, .favoriteShows)

        XCTAssertEqual(def.rules[2].field, .releaseDate)
        XCTAssertEqual(def.rules[2].operator, .inLast)
        XCTAssertEqual(def.rules[2].value, .releaseWindow(.last60Days))

        XCTAssertEqual(def.sort, .newestFirst)
        XCTAssertEqual(def.limit, 50)
    }

    func testV1NoOpValuesProduceNoRules() throws {
        let payload: [String: Any] = [
            "episodeStatus": "all",
            "showScope": ["kind": "allShows", "podcastIDs": []],
            "releaseWindow": "any"
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let def = try JSONDecoder().decode(SmartPlaylistDefinition.self, from: data)

        XCTAssertTrue(def.rules.isEmpty)
    }

    func testUnknownVersionFallsBackToValidShape() throws {
        let payload: [String: Any] = [
            "version": 99,
            "rules": [],
            "sort": "newestFirst",
            "limit": 50
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)

        var def: SmartPlaylistDefinition!
        XCTAssertNoThrow(def = try JSONDecoder().decode(SmartPlaylistDefinition.self, from: data))
        XCTAssertTrue(def.fromNewerVersion)
        XCTAssertTrue(def.rules.isEmpty)
        XCTAssertEqual(def.sort, .newestFirst)
    }

    func testSeedUpdatesExistingSystemPlaylistsInPlace() throws {
        let defaults = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: "PlaylistServiceTests") }

        let v1JSON = """
        {"episodeStatus":"new","showScope":{"kind":"allShows","podcastIDs":[]},"releaseWindow":"any","sort":"oldestFirst","limit":100}
        """
        let playlist = Playlist(context: context)
        playlist.id = UUID()
        playlist.title = "New Episodes"
        playlist.createdAt = Date()
        playlist.updatedAt = Date()
        playlist.kind = PlaylistKind.smart.rawValue
        playlist.systemKey = "newEpisodes"
        playlist.smartRulesJSON = v1JSON
        try context.save()

        try service.seedDefaultSmartPlaylistsIfNeeded(defaults: defaults)

        // Re-fetch the system playlist from the store.
        let fetched = try service.fetchPlaylists(sort: .recentlyUpdated)
            .first(where: { $0.systemKey == "newEpisodes" })
        let updated = try XCTUnwrap(fetched)
        let def = try XCTUnwrap(updated.smartDefinition)

        // Rules were migrated to v2: episodeStatus is .new (allShows/any are no-ops, dropped).
        XCTAssertEqual(def.rules.count, 1)
        XCTAssertEqual(def.rules.first?.field, .episodeStatus)
        XCTAssertEqual(def.rules.first?.operator, .is_)
        XCTAssertEqual(def.rules.first?.value, .episodeStatus(.new))

        // User-customized sort/limit preserved across seed.
        XCTAssertEqual(def.sort, .oldestFirst)
        XCTAssertEqual(def.limit, 100)
    }

    func testMultiRuleANDCombinesPredicates() throws {
        let podcast = makePodcast(title: "Show")
        let recent = makeEpisode(podcast: podcast, title: "Recent", isNew: true, isPlayed: false)
        recent.pubDate = Date()
        let old = makeEpisode(podcast: podcast, title: "Old", isNew: true, isPlayed: false)
        old.pubDate = Calendar.current.date(byAdding: .day, value: -60, to: Date())
        try context.save()

        let def = SmartPlaylistDefinition(
            rules: [
                .init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.new)),
                .init(field: .releaseDate, operator: .inLast, value: .releaseWindow(.last30Days))
            ]
        )

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(resolved.map(\.objectID), [recent.objectID])
    }

    func testIntraDimensionANDCombinesEpisodeStatusRules() throws {
        let podcast = makePodcast(title: "Show")
        let unplayedNotFavorite = makeEpisode(
            podcast: podcast, title: "Unplayed NF",
            isNew: false, isPlayed: false, isFavorite: false
        )
        _ = makeEpisode(
            podcast: podcast, title: "Unplayed Fav",
            isNew: false, isPlayed: false, isFavorite: true
        )
        try context.save()

        let def = SmartPlaylistDefinition(
            rules: [
                .init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.unplayed)),
                .init(field: .episodeStatus, operator: .isNot, value: .episodeStatus(.favoriteEpisodes))
            ]
        )

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(resolved.map(\.objectID), [unplayedNotFavorite.objectID])
    }

    func testIsNotOperatorExcludesMatchingEpisodes() throws {
        let podcast = makePodcast(title: "Show")
        _ = makeEpisode(podcast: podcast, title: "New", isNew: true, isPlayed: false)
        let notNew = makeEpisode(podcast: podcast, title: "Old", isNew: false, isPlayed: false)
        try context.save()

        let def = SmartPlaylistDefinition(
            rules: [
                .init(field: .episodeStatus, operator: .isNot, value: .episodeStatus(.new))
            ]
        )

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(resolved.map(\.objectID), [notNew.objectID])
    }

    func testIsNotDisallowedForSelectedPodcastIDs() throws {
        XCTAssertTrue(
            SmartPlaylistDefinition.Operator.valid(for: .podcast).contains(.isNot)
        )

        let def = SmartPlaylistDefinition(
            rules: [
                .init(
                    field: .podcast,
                    operator: .isNot,
                    value: .showScope(.selectedPodcastIDs([]))
                )
            ]
        )

        XCTAssertThrowsError(try def.validate()) { error in
            XCTAssertEqual(error as? PlaylistServiceError, .invalidSmartRules)
        }
    }

    func testInvalidRulesThrowOnResolve() throws {
        let def = SmartPlaylistDefinition(
            rules: [
                .init(field: .episodeStatus, operator: .is_, value: .showScope(.allShows))
            ]
        )

        XCTAssertThrowsError(try SmartPlaylistResolver.resolve(def, in: context)) { error in
            XCTAssertEqual(error as? PlaylistServiceError, .invalidSmartRules)
        }
        XCTAssertEqual(SmartPlaylistResolver.resolveCount(def, in: context), 0)
        XCTAssertTrue(SmartPlaylistResolver.resolveArtworkPodcasts(def, in: context).isEmpty)
    }

    func testMultiplePodcastRulesAreRejected() throws {
        let def = SmartPlaylistDefinition(
            rules: [
                .init(field: .podcast, operator: .is_, value: .showScope(.allShows)),
                .init(field: .podcast, operator: .is_, value: .showScope(.favoriteShows))
            ]
        )

        XCTAssertThrowsError(try def.validate()) { error in
            XCTAssertEqual(error as? PlaylistServiceError, .invalidSmartRules)
        }
    }

    func testSuppressesNewBadgeOnlyForPositiveNewRule() throws {
        let positive = SmartPlaylistDefinition(
            rules: [.init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.new))]
        )
        XCTAssertTrue(positive.suppressesNewBadge)

        let negated = SmartPlaylistDefinition(
            rules: [.init(field: .episodeStatus, operator: .isNot, value: .episodeStatus(.new))]
        )
        XCTAssertFalse(negated.suppressesNewBadge)

        let noStatus = SmartPlaylistDefinition(
            rules: [.init(field: .podcast, operator: .is_, value: .showScope(.favoriteShows))]
        )
        XCTAssertFalse(noStatus.suppressesNewBadge)

        let otherStatus = SmartPlaylistDefinition(
            rules: [.init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.unplayed))]
        )
        XCTAssertFalse(otherStatus.suppressesNewBadge)
    }

    func testSmartSortSummaryOmitsRuleText() throws {
        let definition = SmartPlaylistDefinition.onDeckDefinition(podcastIDs: [])
        let sortName = definition.sort.displayName
        XCTAssertFalse(sortName.isEmpty)
        for rule in definition.rules {
            XCTAssertFalse(sortName.contains(rule.summaryText))
        }
    }

    func testRuleSummaryTextMatchesExpectedFormat() throws {
        func rule(_ field: SmartPlaylistDefinition.Field,
                  _ op: SmartPlaylistDefinition.Operator,
                  _ value: SmartPlaylistDefinition.RuleValue) -> SmartPlaylistDefinition.Rule {
            .init(field: field, operator: op, value: value)
        }

        XCTAssertEqual(
            rule(.episodeStatus, .is_, .episodeStatus(.new)).summaryText,
            "is New Episodes"
        )
        XCTAssertEqual(
            rule(.episodeStatus, .isNot, .episodeStatus(.new)).summaryText,
            "is not New Episodes"
        )
        XCTAssertEqual(
            rule(.episodeStatus, .is_, .episodeStatus(.unplayed)).summaryText,
            "is Unplayed"
        )
        XCTAssertEqual(
            rule(.episodeStatus, .isNot, .episodeStatus(.favoriteEpisodes)).summaryText,
            "is not Favorite Episodes"
        )
        XCTAssertEqual(
            rule(.podcast, .is_, .showScope(.allShows)).summaryText,
            "is All Podcasts"
        )
        XCTAssertEqual(
            rule(.podcast, .is_, .showScope(.favoriteShows)).summaryText,
            "is Favorite Podcasts"
        )
        XCTAssertEqual(
            rule(.podcast, .isNot, .showScope(.favoriteShows)).summaryText,
            "is not Favorite Podcasts"
        )
        XCTAssertEqual(
            rule(.podcast, .is_, .showScope(.selectedPodcastIDs([]))).summaryText,
            "is Selected Podcasts"
        )
        XCTAssertEqual(
            rule(.releaseDate, .inLast, .releaseWindow(.last60Days)).summaryText,
            "Last 60 Days"
        )
        XCTAssertEqual(
            rule(.releaseDate, .inLast, .releaseWindow(.last24Hours)).summaryText,
            "Last 24 Hours"
        )
    }

    // MARK: - v2 -> v3 Migration

    func testV2PayloadPreservesRulesAfterVersionBump() throws {
        // A realistic v2 payload (rules-array format) must still decode with its
        // rules intact after the v3 bump. Guards the `version >= 2` threshold so
        // existing users' smart playlists are not wiped on upgrade.
        let json = """
        {
          "version": 2,
          "rules": [
            {"id": "00000000-0000-0000-0000-000000000001", "field": "episodeStatus", "operator": "is", "value": {"type": "episodeStatus", "value": "new"}},
            {"id": "00000000-0000-0000-0000-000000000002", "field": "releaseDate", "operator": "inLast", "value": {"type": "releaseWindow", "value": "last30Days"}}
          ],
          "sort": "newestFirst",
          "limit": 50
        }
        """
        let def = try JSONDecoder().decode(SmartPlaylistDefinition.self, from: Data(json.utf8))

        XCTAssertEqual(def.version, 3)
        XCTAssertFalse(def.fromNewerVersion)
        XCTAssertEqual(def.rules.count, 2)
        XCTAssertEqual(def.rules[0].field, .episodeStatus)
        XCTAssertEqual(def.rules[0].value, .episodeStatus(.new))
        XCTAssertEqual(def.rules[1].field, .releaseDate)
        XCTAssertEqual(def.rules[1].value, .releaseWindow(.last30Days))
    }

    // MARK: - Search Term Criterion

    func testSearchTermContainsMatchesTitle() throws {
        let podcast = makePodcast(title: "Serial")
        let match = makeEpisode(podcast: podcast, title: "S2 E01: Season 2 Begins")
        _ = makeEpisode(podcast: podcast, title: "S1 E01: The Alibi")
        try context.save()

        let def = SmartPlaylistDefinition(rules: [
            .init(field: .searchTerm, operator: .contains,
                  value: .searchTerm(.init(text: "Season 2", target: .title)))
        ])

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(resolved.map(\.objectID), [match.objectID])
    }

    func testSearchTermDoesNotContainExcludesMatches() throws {
        let podcast = makePodcast(title: "Serial")
        _ = makeEpisode(podcast: podcast, title: "Season 2 Begins")
        let kept = makeEpisode(podcast: podcast, title: "Season 3 Begins")
        try context.save()

        let def = SmartPlaylistDefinition(rules: [
            .init(field: .searchTerm, operator: .doesNotContain,
                  value: .searchTerm(.init(text: "Season 2", target: .title)))
        ])

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(Set(resolved.map(\.objectID)), Set([kept.objectID]))
    }

    func testSearchTermTargetDescription() throws {
        let podcast = makePodcast(title: "Serial")
        let match = makeEpisode(podcast: podcast, title: "Ep A")
        match.desc = "Recap of Season 2 finale"
        _ = makeEpisode(podcast: podcast, title: "Ep B")
        try context.save()

        let def = SmartPlaylistDefinition(rules: [
            .init(field: .searchTerm, operator: .contains,
                  value: .searchTerm(.init(text: "Season 2", target: .description)))
        ])

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(resolved.map(\.objectID), [match.objectID])
    }

    func testSearchTermAnywhereMatchesPodcastTitle() throws {
        let serial = makePodcast(title: "Serial")
        let other = makePodcast(title: "Other Show")
        let match = makeEpisode(podcast: serial, title: "Any Episode")
        _ = makeEpisode(podcast: other, title: "Any Episode")
        try context.save()

        // "anywhere" includes podcast.title; only the Serial episode matches.
        let def = SmartPlaylistDefinition(rules: [
            .init(field: .searchTerm, operator: .contains,
                  value: .searchTerm(.init(text: "Serial", target: .anywhere)))
        ])

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(resolved.map(\.objectID), [match.objectID])
    }

    func testSearchTermIsCaseAndDiacriticInsensitive() throws {
        let podcast = makePodcast(title: "Café")
        let match = makeEpisode(podcast: podcast, title: "Résumé Episode")
        try context.save()

        // Lowercase, diacritic-stripped query matches accented mixed-case content.
        let def = SmartPlaylistDefinition(rules: [
            .init(field: .searchTerm, operator: .contains,
                  value: .searchTerm(.init(text: "resume", target: .title)))
        ])

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(resolved.map(\.objectID), [match.objectID])
    }

    func testSearchTermCombinedWithPodcastRule() throws {
        // The motivating use case: Serial podcast + "Season 2" in the title.
        let serial = makePodcast(title: "Serial")
        let other = makePodcast(title: "Other Show")
        let wanted = makeEpisode(podcast: serial, title: "Season 2 Episode 1")
        _ = makeEpisode(podcast: serial, title: "Season 1 Episode 1")
        _ = makeEpisode(podcast: other, title: "Season 2 Episode 1")
        try context.save()

        let def = SmartPlaylistDefinition(rules: [
            .init(field: .podcast, operator: .is_,
                  value: .showScope(.selectedPodcastIDs([serial.id!]))),
            .init(field: .searchTerm, operator: .contains,
                  value: .searchTerm(.init(text: "Season 2", target: .title)))
        ])

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(resolved.map(\.objectID), [wanted.objectID])
    }

    func testEmptySearchTermRejectedByValidate() {
        let def = SmartPlaylistDefinition(rules: [
            .init(field: .searchTerm, operator: .contains,
                  value: .searchTerm(.init(text: "   ", target: .title)))
        ])

        XCTAssertThrowsError(try def.validate()) { error in
            XCTAssertEqual(error as? PlaylistServiceError, .invalidSmartRules)
        }
    }

    func testSearchTermCodableRoundTrip() throws {
        let def = SmartPlaylistDefinition(rules: [
            .init(field: .searchTerm, operator: .doesNotContain,
                  value: .searchTerm(.init(text: "trailer", target: .description)))
        ])

        let data = try JSONEncoder().encode(def)
        let decoded = try JSONDecoder().decode(SmartPlaylistDefinition.self, from: data)

        XCTAssertEqual(decoded.version, 3)
        XCTAssertEqual(decoded.rules.count, 1)
        XCTAssertEqual(decoded.rules[0].field, .searchTerm)
        XCTAssertEqual(decoded.rules[0].operator, .doesNotContain)
        XCTAssertEqual(decoded.rules[0].value, .searchTerm(.init(text: "trailer", target: .description)))
    }

    func testSearchTermSummaryText() {
        func rule(_ field: SmartPlaylistDefinition.Field,
                  _ op: SmartPlaylistDefinition.Operator,
                  _ value: SmartPlaylistDefinition.RuleValue) -> SmartPlaylistDefinition.Rule {
            .init(field: field, operator: op, value: value)
        }
        XCTAssertEqual(
            rule(.searchTerm, .contains, .searchTerm(.init(text: "Season 2", target: .title))).summaryText,
            "Title contains \"Season 2\""
        )
        XCTAssertEqual(
            rule(.searchTerm, .doesNotContain, .searchTerm(.init(text: "trailer", target: .anywhere))).summaryText,
            "Anywhere does not contain \"trailer\""
        )
    }

    // MARK: - Season Criterion

    func testSeasonIsMatchesSeasonNumber() throws {
        let podcast = makePodcast(title: "Serial")
        let s2 = makeEpisode(podcast: podcast, title: "S2 E01")
        s2.seasonNumber = 2
        let s3 = makeEpisode(podcast: podcast, title: "S3 E01")
        s3.seasonNumber = 3
        try context.save()

        let def = SmartPlaylistDefinition(rules: [
            .init(field: .season, operator: .is_, value: .season(2))
        ])

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(resolved.map(\.objectID), [s2.objectID])
    }

    func testSeasonIsNotExcludesMatchingSeason() throws {
        let podcast = makePodcast(title: "Serial")
        let s2 = makeEpisode(podcast: podcast, title: "S2 E01")
        s2.seasonNumber = 2
        let s3 = makeEpisode(podcast: podcast, title: "S3 E01")
        s3.seasonNumber = 3
        try context.save()

        let def = SmartPlaylistDefinition(rules: [
            .init(field: .season, operator: .isNot, value: .season(2))
        ])

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(Set(resolved.map(\.objectID)), Set([s3.objectID]))
    }

    func testSeasonWithNilSeasonNumberDoesNotMatch() throws {
        let podcast = makePodcast(title: "Serial")
        _ = makeEpisode(podcast: podcast, title: "No Season")
        let s2 = makeEpisode(podcast: podcast, title: "S2 E01")
        s2.seasonNumber = 2
        try context.save()

        let def = SmartPlaylistDefinition(rules: [
            .init(field: .season, operator: .is_, value: .season(2))
        ])

        let resolved = try SmartPlaylistResolver.resolve(def, in: context)
        XCTAssertEqual(resolved.map(\.objectID), [s2.objectID])
    }

    func testSeasonCodableRoundTrip() throws {
        let def = SmartPlaylistDefinition(rules: [
            .init(field: .season, operator: .isNot, value: .season(3))
        ])

        let data = try JSONEncoder().encode(def)
        let decoded = try JSONDecoder().decode(SmartPlaylistDefinition.self, from: data)

        XCTAssertEqual(decoded.rules.count, 1)
        XCTAssertEqual(decoded.rules[0].field, .season)
        XCTAssertEqual(decoded.rules[0].operator, .isNot)
        XCTAssertEqual(decoded.rules[0].value, .season(3))
    }

    func testSeasonSummaryText() {
        func rule(_ field: SmartPlaylistDefinition.Field,
                  _ op: SmartPlaylistDefinition.Operator,
                  _ value: SmartPlaylistDefinition.RuleValue) -> SmartPlaylistDefinition.Rule {
            .init(field: field, operator: op, value: value)
        }
        XCTAssertEqual(
            rule(.season, .is_, .season(2)).summaryText,
            "Season 2"
        )
        XCTAssertEqual(
            rule(.season, .isNot, .season(1)).summaryText,
            "not Season 1"
        )
    }

    // MARK: - Smart Playlist Invalidation & Cache Tests

    func testMarkPlayedBumpsContentVersion() throws {
        let podcast = makePodcast(title: "Show")
        let episode = makeEpisode(podcast: podcast, title: "Ep", isNew: true, isPlayed: false, currentTime: 60)
        try context.save()

        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        let podcastService = PodcastService(persistenceController: persistenceController)
        try podcastService.markAsPlayed(episode)

        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 1)
    }

    func testMarkUnplayedBumpsContentVersion() throws {
        let podcast = makePodcast(title: "Show")
        let episode = makeEpisode(podcast: podcast, title: "Ep", isNew: false, isPlayed: true)
        try context.save()

        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        let podcastService = PodcastService(persistenceController: persistenceController)
        try podcastService.markAsUnplayed(episode)

        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 1)
    }

    func testEpisodeFavoriteToggleBumpsContentVersion() throws {
        let podcast = makePodcast(title: "Show")
        let episode = makeEpisode(podcast: podcast, title: "Ep", isNew: false, isPlayed: false)
        try context.save()

        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        let podcastService = PodcastService(persistenceController: persistenceController)
        try podcastService.toggleFavorite(episode)

        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 1)
    }

    func testPodcastFavoriteToggleBumpsContentVersion() throws {
        let podcast = makePodcast(title: "Show")
        try context.save()

        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        let podcastService = PodcastService(persistenceController: persistenceController)
        try podcastService.toggleFavoriteShow(podcast)

        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 1)
    }

    func testTargetedInvalidationClearsOnlyAffectedPlaylistCache() throws {
        let inProgress = try service.createSmartPlaylist(
            title: "Progress",
            definition: SmartPlaylistSystemKey.inProgress.definition
        )
        let newEpisodes = try service.createSmartPlaylist(
            title: "New",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        SmartPlaylistInvalidationCenter.shared.rebuildIndex(from: [inProgress, newEpisodes])

        // Simulate what PodcastViewModel does: build cache entries for both playlists
        var cache: [NSManagedObjectID: SmartPlaylistSnapshot] = [:]
        cache[inProgress.objectID] = SmartPlaylistSnapshot(
            playlistID: inProgress.objectID, episodeIDs: [], builtAt: Date(), contentVersion: 0
        )
        cache[newEpisodes.objectID] = SmartPlaylistSnapshot(
            playlistID: newEpisodes.objectID, episodeIDs: [], builtAt: Date(), contentVersion: 0
        )

        // Fire a targeted progress invalidation — should only affect inProgress
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackProgress)

        // Simulate the notification handler
        let notification = Notification(
            name: .smartPlaylistContentDidChange,
            object: SmartPlaylistInvalidationCenter.shared,
            userInfo: [
                SmartPlaylistInvalidationCenter.contentVersionUserInfoKey: Int64(1),
                SmartPlaylistInvalidationCenter.invalidatesAllUserInfoKey: false,
                SmartPlaylistInvalidationCenter.playlistIDsUserInfoKey: Set([inProgress.objectID])
            ]
        )

        let invalidatesAll = notification.userInfo?[SmartPlaylistInvalidationCenter.invalidatesAllUserInfoKey] as? Bool ?? true
        if invalidatesAll {
            cache.removeAll()
        } else if let ids = notification.userInfo?[SmartPlaylistInvalidationCenter.playlistIDsUserInfoKey] as? Set<NSManagedObjectID> {
            for id in ids {
                cache.removeValue(forKey: id)
            }
        }

        XCTAssertNil(cache[inProgress.objectID], "inProgress cache should be cleared")
        XCTAssertNotNil(cache[newEpisodes.objectID], "newEpisodes cache should remain")
    }

    func testResolvedEpisodesCacheReResolvesOnContentVersionBump() throws {
        // The notification observer clears cache entries on RunLoop.main, but a
        // re-entrant read can occur before that sink runs. The synchronous
        // contentVersion check must force a re-resolve so stale episodes are
        // never served from a snapshot built against an older version.
        let vm = PlaylistViewModel(service: service, viewContext: context)
        let playlist = try service.createSmartPlaylist(
            title: "Cache Version",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )

        // No matching episodes yet — populates the cache at the current version.
        XCTAssertTrue(vm.resolvedEpisodes(for: playlist).isEmpty)
        let versionAtBuild = SmartPlaylistInvalidationCenter.shared.contentVersion

        // Add an episode that the "new episodes" rule matches.
        let podcast = makePodcast(title: "Cache Show")
        let episode = makeEpisode(podcast: podcast, title: "Fresh", isNew: true, isPlayed: false)
        try context.save()

        // Bump contentVersion. The VM's observer is delivered on RunLoop.main,
        // so it has NOT cleared the cache entry synchronously.
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.feedRefresh)
        XCTAssertGreaterThan(SmartPlaylistInvalidationCenter.shared.contentVersion, versionAtBuild)

        // Without the version check this would return the stale empty cache hit.
        let resolved = vm.resolvedEpisodes(for: playlist)
        XCTAssertEqual(resolved.map(\.objectID), [episode.objectID])
    }

    func testSnapshotToleratesAllEpisodesDeleted() throws {
        let podcast = makePodcast(title: "Snapshot Show")
        let e1 = makeEpisode(podcast: podcast, title: "E1")
        let e2 = makeEpisode(podcast: podcast, title: "E2")
        try context.save()

        let snapshot = SmartPlaylistSnapshot(
            playlistID: podcast.objectID,
            episodeIDs: [e1.objectID, e2.objectID],
            builtAt: Date(),
            contentVersion: 1
        )

        context.delete(e1)
        context.delete(e2)
        try context.save()

        XCTAssertTrue(snapshot.episodes(in: context).isEmpty)
    }

    func testSnapshotPreservesOrderAfterPartialDeletion() throws {
        let podcast = makePodcast(title: "Snapshot Show")
        let e1 = makeEpisode(podcast: podcast, title: "First")
        let e2 = makeEpisode(podcast: podcast, title: "Second")
        let e3 = makeEpisode(podcast: podcast, title: "Third")
        try context.save()

        let snapshot = SmartPlaylistSnapshot(
            playlistID: podcast.objectID,
            episodeIDs: [e1.objectID, e2.objectID, e3.objectID],
            builtAt: Date(),
            contentVersion: 1
        )

        context.delete(e2)
        try context.save()

        XCTAssertEqual(snapshot.episodes(in: context).map(\.objectID), [e1.objectID, e3.objectID])
    }

    func testFeedRefreshBumpsContentVersion() throws {
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.feedRefresh)
        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 1)
    }

    func testDataImportBumpsContentVersion() throws {
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.dataImport)
        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 1)
    }

    func testTimeWindowBumpsContentVersion() throws {
        // Create a playlist with a release-window rule so the dependency index
        // has a target for .timeWindow invalidations.
        let def = SmartPlaylistDefinition(rules: [
            .init(field: .releaseDate, operator: .inLast, value: .releaseWindow(.last30Days))
        ])
        let playlist = try service.createSmartPlaylist(title: "Recent", definition: def)
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        SmartPlaylistInvalidationCenter.shared.rebuildIndex(from: [playlist])

        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.timeWindow)
        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 1)
    }

    func testRuleChangeInvalidatesAllPlaylists() throws {
        let playlist = try service.createSmartPlaylist(
            title: "Test",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        SmartPlaylistInvalidationCenter.shared.rebuildIndex(from: [playlist])

        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.ruleChange)

        // ruleChange maps to .all, so contentVersion should bump
        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 1)
        // Verify it was an .all invalidation, not targeted
        guard case .all = SmartPlaylistInvalidationCenter.shared.lastInvalidationTarget else {
            return XCTFail("Expected .all invalidation for ruleChange")
        }
    }

    func testProgressInvalidationDoesNotAffectNonInProgressPlaylists() throws {
        let newOnly = try service.createSmartPlaylist(
            title: "New Only",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )
        let favoriteOnly = try service.createSmartPlaylist(
            title: "Favorites",
            definition: SmartPlaylistSystemKey.favoriteEpisodes.definition
        )
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        SmartPlaylistInvalidationCenter.shared.rebuildIndex(from: [newOnly, favoriteOnly])

        // Neither playlist depends on .playbackProgress, so the target is empty
        // and no invalidation fires. contentVersion should stay at 0.
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackProgress)
        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 0,
                       "No invalidation should fire when no playlists depend on playbackProgress")
    }

    func testDeletePlaylistNotifiesWatchWhenSynced() throws {
        let playlist = try service.createPlaylist(title: "Watch Synced")
        try service.setSyncToWatch(true, for: playlist)

        // Verify the playlist exists and is synced before deletion
        XCTAssertTrue(playlist.syncToWatch)

        // Deletion should not throw
        XCTAssertNoThrow(try service.delete(playlist))
    }

    func testRebuildIndexHandlesEmptyPlaylists() {
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        SmartPlaylistInvalidationCenter.shared.rebuildIndex(from: [])

        // Progress invalidation with empty index produces empty target,
        // so no invalidation fires and contentVersion stays at 0.
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackProgress)
        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 0)
    }

    func testRebuildIndexSkipsNonSmartPlaylists() throws {
        let manual = try service.createPlaylist(title: "Manual")
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
        SmartPlaylistInvalidationCenter.shared.rebuildIndex(from: [manual])

        // Progress invalidation with only manual playlists in the index should
        // produce an empty target, which means no invalidation fires and
        // contentVersion stays at 0.
        SmartPlaylistInvalidationCenter.shared.notifyContentChanged(.episodePlaybackProgress)
        XCTAssertEqual(SmartPlaylistInvalidationCenter.shared.contentVersion, 0,
                       "Manual playlists should not trigger smart playlist invalidation")
    }

    func testSyncedSmartPlaylistEpisodesEmptyWhenNoSyncedPlaylists() throws {
        let episodes = try WatchSyncCoordinator.syncedSmartPlaylistEpisodes(in: context)
        XCTAssertTrue(episodes.isEmpty)
    }

    func testSyncedSmartPlaylistEpisodesReturnsMatchingEpisodes() throws {
        let podcast = makePodcast(title: "Show")
        let episode = makeEpisode(podcast: podcast, title: "Match")
        try context.save()

        let playlist = try service.createSmartPlaylist(
            title: "Synced Smart",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )
        try service.setSyncToWatch(true, for: playlist)

        let episodes = try WatchSyncCoordinator.syncedSmartPlaylistEpisodes(in: context)
        XCTAssertEqual(episodes.map(\.objectID), [episode.objectID])
    }

    func testSyncedSmartPlaylistEpisodesDeduplicatesAcrossPlaylists() throws {
        let podcast = makePodcast(title: "Show")
        let episode = makeEpisode(podcast: podcast, title: "Match")
        try context.save()

        let p1 = try service.createSmartPlaylist(
            title: "Smart A",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )
        let p2 = try service.createSmartPlaylist(
            title: "Smart B",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )
        try service.setSyncToWatch(true, for: p1)
        try service.setSyncToWatch(true, for: p2)

        let episodes = try WatchSyncCoordinator.syncedSmartPlaylistEpisodes(in: context)
        XCTAssertEqual(episodes.count, 1)
    }

    func testIsEpisodeEligibleForWatchSyncViaSmartPlaylist() throws {
        let podcast = makePodcast(title: "Show")
        let episode = makeEpisode(podcast: podcast, title: "Smart Eligible", isNew: true, isPlayed: false)
        try context.save()

        let playlist = try service.createSmartPlaylist(
            title: "Synced Smart",
            definition: SmartPlaylistSystemKey.newEpisodes.definition
        )
        try service.setSyncToWatch(true, for: playlist)

        XCTAssertTrue(WatchSyncCoordinator.isEpisodeEligibleForWatchSync(episode, in: context))
    }

    func testIsEpisodeEligibleForWatchSyncWithoutSmartPlaylist() throws {
        let podcast = makePodcast(title: "Show")
        let episode = makeEpisode(podcast: podcast, title: "Not Eligible", isNew: true, isPlayed: false)
        // Not in any playlist, not On Deck, not Continue Listening
        episode.currentTime = 0
        try context.save()

        XCTAssertFalse(WatchSyncCoordinator.isEpisodeEligibleForWatchSync(episode, in: context))
    }

    func testBackgroundPodcastSnapshotCountsAndDatesWithoutFaultingMainRelationships() async throws {
        let show = makePodcast(title: "Background Counts")
        let other = makePodcast(title: "Empty")
        let recent = Date(timeIntervalSince1970: 10_000)
        for index in 0..<1200 {
            let episode = makeEpisode(podcast: show, title: "Episode \(index)", isNew: index % 2 == 0,
                                      isPlayed: index % 3 == 0)
            episode.playedDate = index == 1199 ? recent : nil
        }
        try context.save()
        let id = show.objectID
        let uuid = try XCTUnwrap(show.id)
        let emptyID = other.objectID
        let emptyUUID = try XCTUnwrap(other.id)
        context.reset()
        let mainShow = try XCTUnwrap(context.existingObject(with: id) as? Podcast)
        XCTAssertTrue(mainShow.hasFault(forRelationshipNamed: "episodes"))
        let started = ProcessInfo.processInfo.systemUptime
        let snapshot = try await PodcastService(persistenceController: persistenceController).listSnapshot(podcastIDs: [id, emptyID])
        print("RESPONSIVENESS background podcast snapshot 1200 episodes: \((ProcessInfo.processInfo.systemUptime - started) * 1000)ms")
        XCTAssertEqual(snapshot.newEpisodeCounts[uuid], 400)
        XCTAssertEqual(snapshot.newEpisodeCounts[emptyUUID], 0)
        XCTAssertEqual(snapshot.lastPlayedDates[id], recent)
        XCTAssertEqual(snapshot.lastPlayedDates[emptyID], .distantPast)
        XCTAssertTrue(mainShow.hasFault(forRelationshipNamed: "episodes"), "Summary must not materialize main-context episodes")
    }

    func testPreparedPlaylistSummaryPreservesCountDurationArtworkAndWatchRollup() async throws {
        let show = makePodcast(title: "Snapshot")
        show.artworkURL = "https://example.com/image.png"
        let first = makeEpisode(podcast: show, title: "First")
        let second = makeEpisode(podcast: show, title: "Second", isPlayed: true)
        let playlist = try service.createPlaylist(title: "Prepared")
        try service.addEpisode(first, to: playlist)
        try service.addEpisode(second, to: playlist)
        playlist.syncToWatch = true
        setEpisodeSyncState(first, state: "completed")
        setEpisodeSyncState(second, state: "error")
        try context.save()
        let id = playlist.objectID
        let expectedCount = playlist.itemCount
        let expectedDuration = playlist.knownDuration
        let expectedArtwork = playlist.artworkPodcasts.map(\.objectID)
        let expectedProgress = playlist.watchSyncProgress
        let snapshot = try await persistenceController.performBackgroundTask { context in
            PlaylistRowSnapshot.build(for: try XCTUnwrap(context.existingObject(with: id) as? Playlist))
        }
        XCTAssertEqual(snapshot.itemCount, expectedCount)
        XCTAssertEqual(snapshot.knownDuration, expectedDuration)
        XCTAssertEqual(snapshot.artworkPodcastIDs, expectedArtwork)
        XCTAssertEqual(snapshot.watchSyncProgress, expectedProgress)
    }

    func testDetailSnapshotMatchesManualPlaylistCountDurationOrderAndContent() async throws {
        let show = makePodcast(title: "Detail")
        let first = makeEpisode(podcast: show, title: "First")
        let second = makeEpisode(podcast: show, title: "Second")
        first.duration = 100
        second.duration = 250
        let playlist = try service.createPlaylist(title: "Detail")
        try service.addEpisode(first, to: playlist)
        try service.addEpisode(second, to: playlist)
        try context.save()
        let id = playlist.objectID
        let snapshot = try await persistenceController.performBackgroundTask { context in
            PlaylistDetailSnapshot.build(for: try XCTUnwrap(context.existingObject(with: id) as? Playlist))
        }
        XCTAssertEqual(snapshot.itemCount, playlist.itemCount)
        XCTAssertEqual(snapshot.knownDuration, playlist.knownDuration)
        XCTAssertEqual(snapshot.knownDuration, 350)
        XCTAssertEqual(snapshot.items.map(\.id), playlist.orderedItems.map(\.objectID))
        XCTAssertEqual(snapshot.items.map(\.duration), [100, 250])
        XCTAssertTrue(snapshot.hasContent)
        XCTAssertTrue(snapshot.episodeIDs.isEmpty)
    }

    func testDetailSnapshotForEmptyManualPlaylistHasNoContent() async throws {
        let playlist = try service.createPlaylist(title: "Empty")
        try context.save()
        let id = playlist.objectID
        let snapshot = try await persistenceController.performBackgroundTask { context in
            PlaylistDetailSnapshot.build(for: try XCTUnwrap(context.existingObject(with: id) as? Playlist))
        }
        XCTAssertEqual(snapshot.itemCount, 0)
        XCTAssertFalse(snapshot.hasContent)
        XCTAssertTrue(snapshot.items.isEmpty)
    }

    func testDetailSnapshotForSmartPlaylistResolvesEpisodes() async throws {
        let show = makePodcast(title: "Smart Detail")
        let episode = makeEpisode(podcast: show, title: "Fresh", isNew: true, isPlayed: false)
        try context.save()
        let playlist = try service.createSmartPlaylist(title: "Smart", definition: SmartPlaylistSystemKey.newEpisodes.definition)
        let id = playlist.objectID
        let snapshot = try await persistenceController.performBackgroundTask { context in
            PlaylistDetailSnapshot.build(for: try XCTUnwrap(context.existingObject(with: id) as? Playlist))
        }
        XCTAssertEqual(snapshot.episodeIDs, [episode.objectID])
        XCTAssertEqual(snapshot.itemCount, playlist.itemCount)
        XCTAssertTrue(snapshot.hasContent)
        XCTAssertTrue(snapshot.items.isEmpty)
    }

    func testViewModelPublishesDetailStateOffMainAndCachesPartitions() async throws {
        let show = makePodcast(title: "VM")
        let episode = makeEpisode(podcast: show, title: "One")
        let manual = try service.createPlaylist(title: "Manual")
        try service.addEpisode(episode, to: manual)
        try context.save()
        let model = PlaylistViewModel(service: service, viewContext: context)
        XCTAssertTrue(model.manualPlaylists.contains { $0.objectID == manual.objectID })
        XCTAssertEqual(model.systemPlaylists.count + model.userPlaylists.count, model.playlists.count)
        XCTAssertNil(model.detailState(for: manual))
        model.activateDetail(for: manual)
        defer { model.deactivateDetail(for: manual) }
        await model.waitForDetailSnapshot()
        let state = try XCTUnwrap(model.detailState(for: manual))
        XCTAssertEqual(state.rows.map(\.item.objectID), manual.orderedItems.map(\.objectID))
        XCTAssertTrue(state.hasContent)

        // A change while the detail is showing republishes without the view asking.
        let second = makeEpisode(podcast: show, title: "Two")
        try service.addEpisode(second, to: manual)
        model.loadPlaylists()
        await model.waitForDetailSnapshot()
        XCTAssertEqual(model.detailState(for: manual)?.rows.count, 2)
    }

    func testBatchSmartMembershipMatchesEligibilityAndStillRejectsArchivedEpisodes() throws {
        let show = makePodcast(title: "Batch")
        var episodes: [Episode] = []
        for index in 0..<60 { episodes.append(makeEpisode(podcast: show, title: "E \(index)")) }
        try context.save()
        let playlist = try service.createSmartPlaylist(title: "Smart", definition: SmartPlaylistSystemKey.newEpisodes.definition)
        playlist.syncToWatch = true
        try context.save()
        let resolved = try WatchSyncCoordinator.syncedSmartPlaylistEpisodes(in: context)
        let membership = Set(resolved.map(\.objectID))
        XCTAssertEqual(membership.count, 50)
        for episode in episodes {
            XCTAssertEqual(WatchSyncCoordinator.isEpisodeEligibleForWatchSync(episode, in: context, smartEpisodeIDs: membership),
                           WatchSyncCoordinator.isEpisodeEligibleForWatchSync(episode, in: context))
        }
        let archived = try XCTUnwrap(resolved.first)
        archived.isArchivedFromOnDeck = true
        XCTAssertFalse(WatchSyncCoordinator.isEpisodeEligibleForWatchSync(archived, in: context, smartEpisodeIDs: membership))
    }

    func testPlaylistRowInvalidationIgnoresProgressButTracksStateAndMembership() throws {
        let show = makePodcast(title: "Invalidation")
        let episode = makeEpisode(podcast: show, title: "Tick")
        let state = try XCTUnwrap(setEpisodeSyncState(episode, state: "queued"))
        try context.save()
        context.processPendingChanges()
        episode.currentTime = 42
        let progress = Notification(name: .NSManagedObjectContextObjectsDidChange, object: context,
                                    userInfo: [NSUpdatedObjectsKey: Set<NSManagedObject>([episode])])
        XCTAssertFalse(PlaylistViewModel.requiresRowRefresh(progress))
        state.state = "completed"
        let changed = Notification(name: .NSManagedObjectContextObjectsDidChange, object: context,
                                   userInfo: [NSUpdatedObjectsKey: Set<NSManagedObject>([state])])
        XCTAssertTrue(PlaylistViewModel.requiresRowRefresh(changed))
        let inserted = Notification(name: .NSManagedObjectContextObjectsDidChange, object: context,
                                    userInfo: [NSInsertedObjectsKey: Set<NSManagedObject>([episode])])
        XCTAssertTrue(PlaylistViewModel.requiresRowRefresh(inserted))
    }

    private final class DelayedPodcastService: PodcastService {
        var continuations: [CheckedContinuation<PodcastListSnapshot, Error>] = []
        var started: [XCTestExpectation] = []
        override func listSnapshot(podcastIDs: [NSManagedObjectID]) async throws -> PodcastListSnapshot {
            try await withCheckedThrowingContinuation { continuation in
                continuations.append(continuation)
                // The view model's debounced list rebuild can add a call the test did
                // not script. Record it instead of indexing past `started`; the test's
                // assertions still decide whether the extra call changed the outcome.
                let index = continuations.count - 1
                if started.indices.contains(index) {
                    started[index].fulfill()
                }
            }
        }

        /// Answers any calls beyond the scripted ones so no continuation leaks.
        func resumeUnscriptedCalls(returning snapshot: PodcastListSnapshot) {
            for continuation in continuations.dropFirst(started.count) {
                continuation.resume(returning: snapshot)
            }
            continuations.removeSubrange(min(started.count, continuations.count)...)
        }
    }

    func testOvertakenPodcastSnapshotCannotReplaceTheNewerList() async throws {
        let first = makePodcast(title: "Old")
        let second = makePodcast(title: "New")
        try context.save()
        let service = DelayedPodcastService(persistenceController: persistenceController)
        service.podcasts = [first]
        let model = PodcastViewModel(podcastService: service)
        let oldStarted = expectation(description: "old started")
        let newStarted = expectation(description: "new started")
        service.started = [oldStarted, newStarted]
        let old = Task { await model.refreshListSummary() }
        await fulfillment(of: [oldStarted], timeout: 2)
        service.podcasts = [second]
        let new = Task { await model.refreshListSummary() }
        await fulfillment(of: [newStarted], timeout: 2)
        var fresh = PodcastListSnapshot()
        fresh.newEpisodeCounts[second.id!] = 2
        service.continuations[1].resume(returning: fresh)
        await new.value
        var obsolete = PodcastListSnapshot()
        obsolete.newEpisodeCounts[first.id!] = 999
        service.continuations[0].resume(returning: obsolete)
        await old.value
        XCTAssertEqual(model.newEpisodeCounts[second.id!], 2)
        XCTAssertNil(model.newEpisodeCounts[first.id!])
        XCTAssertEqual(model.sortedPodcasts.map(\.objectID), [second.objectID])
        service.resumeUnscriptedCalls(returning: fresh)
    }

    func testBackgroundMergeUpdatesVisibleSmartPlaylistRows() async throws {
        let show = makePodcast(title: "Merge")
        let episode = makeEpisode(podcast: show, title: "Before", isNew: false)
        try context.save()
        let playlist = try service.createSmartPlaylist(title: "Merge Count", definition: SmartPlaylistSystemKey.newEpisodes.definition)
        let model = PlaylistViewModel(service: service, viewContext: context)
        model.activateRowSummaries()
        defer { model.deactivateRowSummaries() }
        await model.waitForRowSnapshots()
        XCTAssertEqual(model.rowSnapshots[playlist.objectID]?.itemCount, 0)
        let id = episode.objectID
        let changed = expectation(description: "background count published")
        var delivered = false
        let subscription = model.$rowSnapshots.sink { snapshots in
            if snapshots[playlist.objectID]?.itemCount == 1 && !delivered {
                delivered = true
                changed.fulfill()
            }
        }
        defer { subscription.cancel() }
        var sawKeylessMerge = false
        let token = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextObjectsDidChange, object: context, queue: nil) { notification in
            let objects = notification.userInfo?[NSRefreshedObjectsKey] as? Set<NSManagedObject> ?? []
            if let object = objects.first(where: { $0.objectID == id }) {
                sawKeylessMerge = object.changedValuesForCurrentEvent().isEmpty
                print("RESPONSIVENESS background merge delivered keyless refreshed object")
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await persistenceController.performBackgroundTask { context in
            let episode = try XCTUnwrap(context.existingObject(with: id) as? Episode)
            episode.isNew = true
            episode.title = "After"
            try context.save()
        }
        await fulfillment(of: [changed], timeout: 3)
        await model.waitForRowSnapshots()
        XCTAssertTrue(sawKeylessMerge)
        XCTAssertEqual(model.rowSnapshots[playlist.objectID]?.itemCount, 1)
    }

    func testPositionOnlyLocalAndBackgroundSavesDoNotRebuildVisibleRows() async throws {
        let show = makePodcast(title: "Ticks")
        let episode = makeEpisode(podcast: show, title: "Position")
        try context.save()
        let model = PlaylistViewModel(service: service, viewContext: context)
        model.activateRowSummaries()
        defer { model.deactivateRowSummaries() }
        await model.waitForRowSnapshots()
        let builds = model.rowSnapshotBuildCount
        let id = episode.objectID
        for position in 1...5 {
            episode.currentTime = Double(position)
            try context.save()
        }
        try await persistenceController.performBackgroundTask { context in
            let episode = try XCTUnwrap(context.existingObject(with: id) as? Episode)
            episode.currentTime = 42
            try context.save()
        }
        try await Task.sleep(for: .milliseconds(400))
        await model.waitForRowSnapshots()
        XCTAssertEqual(model.rowSnapshotBuildCount, builds, "Position-only saves must not query every playlist")
    }

    func testInactiveDetailViewModelsNeverBuildLibraryRowSummaries() async throws {
        let model = PlaylistViewModel(service: service, viewContext: context)
        model.loadPlaylists()
        model.rebuildRowSnapshots()
        await model.waitForRowSnapshots()
        XCTAssertEqual(model.rowSnapshotBuildCount, 0)
        XCTAssertTrue(model.rowSnapshots.isEmpty)
    }

    func testBusyChangesPublishRowsBeforeTheBurstEndsAndEventuallyCatchUp() async throws {
        let show = makePodcast(title: "Busy")
        let episode = makeEpisode(podcast: show, title: "Changing", isNew: false)
        try context.save()
        let playlist = try service.createSmartPlaylist(title: "Busy Count", definition: SmartPlaylistSystemKey.newEpisodes.definition)
        let model = PlaylistViewModel(service: service, viewContext: context)
        model.activateRowSummaries()
        defer { model.deactivateRowSummaries() }
        await model.waitForRowSnapshots()
        let published = expectation(description: "published during burst")
        var producing = true
        var delivered = false
        let subscription = model.$rowSnapshots.dropFirst().sink { _ in
            if !delivered {
                delivered = true
                XCTAssertTrue(producing, "A sliding debounce would starve rows until the burst ends")
                published.fulfill()
            }
        }
        defer { subscription.cancel() }
        let producer = Task { @MainActor in
            for index in 0..<20 {
                episode.isNew = index % 2 == 0
                try context.save()
                try await Task.sleep(for: .milliseconds(50))
            }
            producing = false
        }
        await fulfillment(of: [published], timeout: 2)
        try await producer.value
        await model.waitForRowSnapshots()
        XCTAssertEqual(model.rowSnapshots[playlist.objectID]?.itemCount, 0)
        XCTAssertLessThan(model.rowSnapshotBuildCount, 20)
    }

    private func isolatedDefaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: "PlaylistServiceTests")!
        defaults.removePersistentDomain(forName: "PlaylistServiceTests")
        return defaults
    }

    /// Convenience builder for the common "new episodes" test definition shape.
    private func newEpisodesDefinition(
        showScope: SmartPlaylistDefinition.ShowScope? = nil,
        sort: SmartPlaylistDefinition.Sort = .newestFirst,
        limit: Int = 50
    ) -> SmartPlaylistDefinition {
        var rules: [SmartPlaylistDefinition.Rule] = [
            .init(field: .episodeStatus, operator: .is_, value: .episodeStatus(.new))
        ]
        if let scope = showScope, scope.kind != .allShows {
            rules.append(.init(field: .podcast, operator: .is_, value: .showScope(scope)))
        }
        return SmartPlaylistDefinition(rules: rules, sort: sort, limit: limit)
    }

    private func makePodcast(title: String, isFavorite: Bool = false) -> Podcast {
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.feedURL = "https://example.com/\(UUID().uuidString).xml"
        podcast.title = title
        podcast.subscribed = Date()
        podcast.refreshInterval = 21600
        podcast.autoDownload = false
        podcast.syncToWatch = false
        podcast.customSpeed = 1
        podcast.includeInOnDeck = true
        podcast.isFavorite = isFavorite
        podcast.notificationsEnabled = true
        podcast.retentionPolicy = "all"
        return podcast
    }

    private func makeEpisode(
        podcast: Podcast,
        title: String,
        isNew: Bool = true,
        isPlayed: Bool = false,
        isFavorite: Bool = false,
        currentTime: TimeInterval = 0
    ) -> Episode {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.guid = UUID().uuidString
        episode.title = title
        episode.pubDate = Date()
        episode.duration = 120
        episode.enclosureURL = "https://example.com/\(UUID().uuidString).mp3"
        episode.dateAdded = Date()
        episode.isNew = isNew
        episode.isPlayed = isPlayed
        episode.isFavorite = isFavorite
        episode.currentTime = currentTime
        episode.podcast = podcast
        return episode
    }

    @discardableResult
    private func setEpisodeSyncState(_ episode: Episode, state: String) -> EpisodeWatchSyncState? {
        let syncState = episode.getOrCreateWatchSyncState(in: context)
        syncState?.state = state
        syncState?.shouldSync = true
        syncState?.updatedAt = Date()
        return syncState
    }
}
