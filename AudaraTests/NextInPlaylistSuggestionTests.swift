import XCTest
import CoreData
@testable import Audara

@MainActor
final class NextInPlaylistSuggestionTests: XCTestCase {
    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!
    private var service: PlaylistService!
    private var defaults: UserDefaults!
    private var store: NextInPlaylistSuggestionStore!
    private let suiteName = "NextInPlaylistSuggestionTests"
    private let autoAdvanceKey = AppPreferenceKey.playlistAutoAdvanceEnabled

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
        service = PlaylistService(viewContext: context)
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        store = NextInPlaylistSuggestionStore(defaults: defaults)
        UserDefaults.standard.removeObject(forKey: autoAdvanceKey)
        SmartPlaylistInvalidationCenter.shared.resetForTesting()
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: autoAdvanceKey)
        defaults.removePersistentDomain(forName: suiteName)
        store = nil
        defaults = nil
        service = nil
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    // MARK: - Next candidate

    func testManualPlaylistNextSkipsFinishedAndExpandsShows() throws {
        let podcast = makePodcast("Show")
        let first = makeEpisode(podcast, "One")
        let finished = makeEpisode(podcast, "Finished", isPlayed: true)
        let third = makeEpisode(podcast, "Three")
        let playlist = try service.createPlaylist(title: "Mix")
        try service.addEpisode(first, to: playlist)
        try service.addEpisode(finished, to: playlist)
        try service.addEpisode(third, to: playlist)
        let items = playlist.orderedItems

        let next = PlaylistNextEntryResolver.nextUnfinishedEpisode(
            in: playlist, currentItemID: items[0].objectID, expandedEpisodeIDs: [], currentEpisodeIndex: 0
        )
        XCTAssertEqual(next?.objectID, third.objectID)

        let end = PlaylistNextEntryResolver.nextUnfinishedEpisode(
            in: playlist, currentItemID: items[2].objectID, expandedEpisodeIDs: [], currentEpisodeIndex: 0
        )
        XCTAssertNil(end, "End of the playlist has no next entry")
    }

    func testManualPlaylistWholeShowContinuesThroughShowThenNextItem() throws {
        let show = makePodcast("Show")
        let a = makeEpisode(show, "A")
        let b = makeEpisode(show, "B")
        let other = makePodcast("Other")
        let tail = makeEpisode(other, "Tail")
        let playlist = try service.createPlaylist(title: "Mix")
        // A whole-show item (the service expands shows into episodes, so build it directly).
        let showItem = PlaylistItem(context: context)
        showItem.id = UUID()
        showItem.addedAt = Date()
        showItem.sortOrder = 0
        showItem.playlist = playlist
        showItem.podcast = show
        try service.addEpisode(tail, to: playlist)

        let next = PlaylistNextEntryResolver.nextUnfinishedEpisode(
            in: playlist, currentItemID: showItem.objectID,
            expandedEpisodeIDs: [a.objectID, b.objectID], currentEpisodeIndex: 0
        )
        XCTAssertEqual(next?.objectID, b.objectID)

        let afterShow = PlaylistNextEntryResolver.nextUnfinishedEpisode(
            in: playlist, currentItemID: showItem.objectID,
            expandedEpisodeIDs: [a.objectID, b.objectID], currentEpisodeIndex: 1
        )
        XCTAssertEqual(afterShow?.objectID, tail.objectID)
    }

    func testSmartPlaylistNextSkipsFinishedAndEndsAtLastEntry() throws {
        let podcast = makePodcast("Show")
        let one = makeEpisode(podcast, "One")
        let finished = makeEpisode(podcast, "Finished", isPlayed: true)
        let three = makeEpisode(podcast, "Three")
        let playlist = try service.createSmartPlaylist(title: "Commute", definition: SmartPlaylistSystemKey.newEpisodes.definition)
        let ids = [one, finished, three].map(\.objectID)

        let next = PlaylistNextEntryResolver.nextUnfinishedEpisode(
            in: playlist, currentItemID: one.objectID, expandedEpisodeIDs: ids, currentEpisodeIndex: 0
        )
        XCTAssertEqual(next?.objectID, three.objectID)

        let end = PlaylistNextEntryResolver.nextUnfinishedEpisode(
            in: playlist, currentItemID: three.objectID, expandedEpisodeIDs: ids, currentEpisodeIndex: 2
        )
        XCTAssertNil(end)
    }

    // MARK: - Store

    func testStoreRoundTripReplacementAndClear() {
        XCTAssertNil(store.load())
        let first = NextInPlaylistSuggestion(playlistID: UUID(), itemID: UUID(), kind: .episode, createdAt: Date(timeIntervalSince1970: 100))
        store.save(first)
        XCTAssertEqual(store.load(), first)
        // A second store over the same defaults sees it (persistence across launches).
        XCTAssertEqual(NextInPlaylistSuggestionStore(defaults: defaults).load(), first)

        let second = NextInPlaylistSuggestion(playlistID: UUID(), itemID: UUID(), kind: .audiobook, createdAt: Date(timeIntervalSince1970: 200))
        store.save(second)
        XCTAssertEqual(store.load(), second, "Newest suggestion wins")

        store.clear(ifPlaylistID: first.playlistID)
        XCTAssertEqual(store.load(), second, "Clearing another playlist leaves it alone")
        store.clear(ifPlaylistID: second.playlistID)
        XCTAssertNil(store.load())
    }

    // MARK: - Home snapshot

    func testSnapshotPinsSuggestionFirstWithLabelAndDeduplicatesOnDeck() throws {
        try seedOnDeckPlaylist()
        let podcast = makePodcast("Show")
        let other = makeEpisode(podcast, "Other")
        let suggested = makeEpisode(podcast, "Suggested")
        let playlist = try service.createPlaylist(title: "Commute")
        try service.addEpisode(suggested, to: playlist)
        try context.save()
        store.save(suggestion(playlist, suggested))

        let snapshot = try HomeViewModel.buildSnapshot(in: context, suggestionStore: store)
        XCTAssertEqual(snapshot.onDeckRows.first?.id, suggested.id)
        XCTAssertEqual(snapshot.onDeckRows.first?.nextInPlaylistLabel, "Next in Commute")
        XCTAssertEqual(snapshot.onDeckRows.filter { $0.id == suggested.id }.count, 1, "Shown once")
        // The other episode keeps its normal On Deck row, without a label, when On Deck lists it.
        if let otherRow = snapshot.onDeckRows.first(where: { $0.id == other.id }) {
            XCTAssertNil(otherRow.nextInPlaylistLabel)
        }
    }

    func testSnapshotShowsSuggestionWithoutAnyOnDeckPlaylist() throws {
        let podcast = makePodcast("Show")
        let suggested = makeEpisode(podcast, "Suggested")
        let playlist = try service.createSmartPlaylist(title: "Commute", definition: SmartPlaylistSystemKey.newEpisodes.definition)
        store.save(suggestion(playlist, suggested))

        let snapshot = try HomeViewModel.buildSnapshot(in: context, suggestionStore: store)
        XCTAssertEqual(snapshot.onDeckRows.map(\.id), [suggested.id])
    }

    func testSnapshotDropsInvalidSuggestions() throws {
        let podcast = makePodcast("Show")
        let playlist = try service.createPlaylist(title: "Commute")

        // Played item
        let played = makeEpisode(podcast, "Played")
        try service.addEpisode(played, to: playlist)
        store.save(suggestion(playlist, played))
        played.isPlayed = true
        var snapshot = try HomeViewModel.buildSnapshot(in: context, suggestionStore: store)
        XCTAssertFalse(snapshot.onDeckRows.contains { $0.nextInPlaylistName != nil })
        XCTAssertNil(store.load())

        // Deleted item
        let doomed = makeEpisode(podcast, "Doomed")
        try service.addEpisode(doomed, to: playlist)
        store.save(suggestion(playlist, doomed))
        let doomedID = doomed.id
        context.delete(doomed)
        try context.save()
        snapshot = try HomeViewModel.buildSnapshot(in: context, suggestionStore: store)
        XCTAssertFalse(snapshot.onDeckRows.contains { $0.id == doomedID })
        XCTAssertNil(store.load())

        // Item no longer in the manual playlist
        let removed = makeEpisode(podcast, "Removed")
        try service.addEpisode(removed, to: playlist)
        store.save(suggestion(playlist, removed))
        if let item = playlist.orderedItems.first(where: { $0.episode == removed }) {
            context.delete(item)
        }
        try context.save()
        snapshot = try HomeViewModel.buildSnapshot(in: context, suggestionStore: store)
        XCTAssertFalse(snapshot.onDeckRows.contains { $0.nextInPlaylistName != nil })
        XCTAssertNil(store.load())

        // Deleted playlist
        let kept = makeEpisode(podcast, "Kept")
        let doomedPlaylist = try service.createPlaylist(title: "Gone")
        try service.addEpisode(kept, to: doomedPlaylist)
        store.save(suggestion(doomedPlaylist, kept))
        try service.delete(doomedPlaylist)
        snapshot = try HomeViewModel.buildSnapshot(in: context, suggestionStore: store)
        XCTAssertFalse(snapshot.onDeckRows.contains { $0.nextInPlaylistName != nil })
        XCTAssertNil(store.load())
    }

    func testSnapshotHidesSuggestionAlreadyInContinueListening() throws {
        let podcast = makePodcast("Show")
        let inProgress = makeEpisode(podcast, "In Progress", currentTime: 30)
        inProgress.playedDate = Date()
        let playlist = try service.createPlaylist(title: "Commute")
        try service.addEpisode(inProgress, to: playlist)
        try context.save()
        store.save(suggestion(playlist, inProgress))

        let snapshot = try HomeViewModel.buildSnapshot(in: context, suggestionStore: store)
        XCTAssertTrue(snapshot.listeningRows.contains { $0.id == inProgress.id })
        XCTAssertFalse(snapshot.onDeckRows.contains { $0.id == inProgress.id })
        XCTAssertNotNil(store.load(), "Still valid, just not shown twice")
    }

    func testClearingSuggestionDoesNotArchiveOrPlayEpisode() throws {
        let podcast = makePodcast("Show")
        let suggested = makeEpisode(podcast, "Suggested")
        let playlist = try service.createPlaylist(title: "Commute")
        try service.addEpisode(suggested, to: playlist)
        store.save(suggestion(playlist, suggested))

        let home = HomeViewModel(viewContext: context, persistenceController: persistenceController, suggestionStore: store)
        home.clearNextSuggestion()

        XCTAssertNil(store.load())
        XCTAssertFalse(suggested.isPlayed)
        XCTAssertFalse(suggested.isArchivedFromOnDeck)
    }

    // MARK: - Completion handling
    // These drive the completion handler with a seeded playlist context instead of loading audio:
    // loading an in-memory episode starts watch-sync work against the shared store and crashes the host.

    private func makePlayer() -> PlayerViewModel {
        let player = PlayerViewModel(viewContext: context)
        player.suggestionStore = store
        return player
    }

    private func finish(_ player: PlayerViewModel) async -> Bool {
        await player.handlePlaylistCompletionNotification(
            Notification(name: .playbackItemDidFinishNaturally, object: nil)
        )
    }

    func testCompletionWithAutoAdvanceOffStoresNextSuggestion() async throws {
        let fixture = try makeFixture()
        let player = makePlayer()
        player.seedPlaylistPlaybackContextForTesting(
            playlist: fixture.playlist, currentItemID: fixture.playlist.orderedItems[0].objectID
        )
        fixture.first.isPlayed = true

        let handled = await finish(player)
        XCTAssertFalse(handled)
        XCTAssertEqual(store.load()?.itemID, fixture.second.id)
        XCTAssertEqual(store.load()?.playlistID, fixture.playlist.id)
    }

    func testCompletionAtEndOfPlaylistClearsItsSuggestion() async throws {
        let fixture = try makeFixture()
        let player = makePlayer()
        player.seedPlaylistPlaybackContextForTesting(
            playlist: fixture.playlist, currentItemID: fixture.playlist.orderedItems[1].objectID
        )
        store.save(suggestion(fixture.playlist, fixture.second))

        let handled = await finish(player)
        XCTAssertFalse(handled)
        XCTAssertNil(store.load())
    }

    func testCompletionWithoutPlaylistContextLeavesSuggestionAlone() async throws {
        let fixture = try makeFixture()
        store.save(suggestion(fixture.playlist, fixture.second))
        let player = makePlayer()

        let handled = await finish(player)
        XCTAssertFalse(handled)
        XCTAssertEqual(store.load()?.itemID, fixture.second.id)
    }

    func testSmartPlaylistCompletionStoresNextUnfinishedEntry() async throws {
        let podcast = makePodcast("Show")
        let one = makeEpisode(podcast, "One")
        let finished = makeEpisode(podcast, "Finished", isPlayed: true)
        let three = makeEpisode(podcast, "Three")
        let playlist = try service.createSmartPlaylist(title: "Commute", definition: SmartPlaylistSystemKey.newEpisodes.definition)
        let player = makePlayer()
        player.seedPlaylistPlaybackContextForTesting(
            playlist: playlist, currentItemID: one.objectID, expandedEpisodes: [one, finished, three], index: 0
        )
        one.isPlayed = true

        let handled = await finish(player)
        XCTAssertFalse(handled)
        XCTAssertEqual(store.load()?.itemID, three.id)
    }

    func testPlayingSuggestedItemConsumesSuggestionAndContinuesPlaylist() async throws {
        let fixture = try makeFixture()
        let third = makeEpisode(fixture.first.podcast!, "Third")
        try service.addEpisode(third, to: fixture.playlist)
        store.save(suggestion(fixture.playlist, fixture.second))
        let player = makePlayer()

        player.adoptSuggestedPlaylistContext(for: fixture.second)
        XCTAssertNil(store.load(), "Suggestion is consumed once the item starts")

        fixture.second.isPlayed = true
        let handled = await finish(player)
        XCTAssertFalse(handled)
        XCTAssertEqual(store.load()?.itemID, third.id, "Finishing it suggests the following entry")
    }

    func testPlayingSomethingElseKeepsSuggestion() throws {
        let fixture = try makeFixture()
        let podcast = fixture.first.podcast!
        let unrelated = makeEpisode(podcast, "Unrelated")
        store.save(suggestion(fixture.playlist, fixture.second))
        let player = makePlayer()

        player.adoptSuggestedPlaylistContext(for: unrelated)
        XCTAssertEqual(store.load()?.itemID, fixture.second.id)
    }

    // MARK: - Helpers

    private struct Fixture {
        let playlist: Playlist
        let first: Episode
        let second: Episode
    }

    private func makeFixture() throws -> Fixture {
        let podcast = makePodcast("Show")
        let first = makeEpisode(podcast, "First")
        let second = makeEpisode(podcast, "Second")
        let playlist = try service.createPlaylist(title: "Commute")
        try service.addEpisode(first, to: playlist)
        try service.addEpisode(second, to: playlist)
        return Fixture(playlist: playlist, first: first, second: second)
    }

    private func seedOnDeckPlaylist() throws {
        _ = try service.createSmartPlaylist(
            title: "On Deck", definition: SmartPlaylistSystemKey.onDeck.definition, systemKey: .onDeck
        )
    }

    private func suggestion(_ playlist: Playlist, _ episode: Episode) -> NextInPlaylistSuggestion {
        NextInPlaylistSuggestion(playlistID: playlist.id!, itemID: episode.id!, kind: .episode, createdAt: Date())
    }

    private func makePodcast(_ title: String) -> Podcast {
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
        podcast.notificationsEnabled = true
        podcast.retentionPolicy = "all"
        return podcast
    }

    private func makeEpisode(_ podcast: Podcast, _ title: String, isPlayed: Bool = false, currentTime: TimeInterval = 0) -> Episode {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.guid = UUID().uuidString
        episode.title = title
        episode.pubDate = Date()
        episode.duration = 120
        episode.enclosureURL = "https://example.com/\(UUID().uuidString).mp3"
        episode.dateAdded = Date()
        episode.isNew = true
        episode.isPlayed = isPlayed
        episode.currentTime = currentTime
        episode.podcast = podcast
        return episode
    }
}
