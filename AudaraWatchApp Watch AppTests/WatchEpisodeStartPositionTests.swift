import Foundation
import Testing
@testable import AudaraWatchApp_Watch_App

/// Newer-wins start position for local episodes (Watch's own vs. the iPhone's lists), and the
/// Continue Listening / On Deck taps that rely on it.
@Suite(.serialized)
struct WatchEpisodeStartPositionTests {
    private typealias Resolver = WatchEpisodePositionResolver

    // MARK: - Pure resolver

    @Test
    func phoneNewer_phoneWins() {
        let r = Resolver.resolve(
            watchPosition: 100, watchUpdatedAt: 1_000,
            phone: .init(position: 600, updatedAt: 2_000)
        )
        #expect(r.source == .phone)
        #expect(r.position == 600)
    }

    @Test
    func watchNewer_watchWins() {
        let r = Resolver.resolve(
            watchPosition: 700, watchUpdatedAt: 3_000,
            phone: .init(position: 600, updatedAt: 2_000)
        )
        #expect(r.source == .watch)
        #expect(r.position == 700)
    }

    @Test
    func equalTimestamps_phoneWins() {
        let r = Resolver.resolve(
            watchPosition: 100, watchUpdatedAt: 2_000,
            phone: .init(position: 600, updatedAt: 2_000)
        )
        #expect(r.source == .phone)
        #expect(r.position == 600)
    }

    @Test
    func phoneNewerAndBehind_stillWins() {
        // Newer wins even when the phone rewound.
        let r = Resolver.resolve(
            watchPosition: 900, watchUpdatedAt: 1_000,
            phone: .init(position: 300, updatedAt: 2_000)
        )
        #expect(r.source == .phone)
        #expect(r.position == 300)
    }

    @Test
    func phoneMissingTimestamp_datedWatchWins() {
        let r = Resolver.resolve(
            watchPosition: 100, watchUpdatedAt: 1_000,
            phone: .init(position: 600, updatedAt: 0)
        )
        #expect(r.source == .watch)
        #expect(r.position == 100)
    }

    @Test
    func watchMissingTimestamp_datedPhoneWins() {
        let r = Resolver.resolve(
            watchPosition: 100, watchUpdatedAt: 0,
            phone: .init(position: 600, updatedAt: 2_000)
        )
        #expect(r.source == .phone)
        #expect(r.position == 600)
    }

    @Test
    func neitherTimestamped_largerPositionWins() {
        let phoneAhead = Resolver.resolve(watchPosition: 100, watchUpdatedAt: 0, phone: .init(position: 600, updatedAt: 0))
        #expect(phoneAhead.source == .phone)
        #expect(phoneAhead.position == 600)

        let watchAhead = Resolver.resolve(watchPosition: 900, watchUpdatedAt: 0, phone: .init(position: 600, updatedAt: 0))
        #expect(watchAhead.source == .watch)
        #expect(watchAhead.position == 900)
    }

    @Test
    func phonePositionZero_neverResetsWatchPosition() {
        let newerPhoneZero = Resolver.resolve(
            watchPosition: 300, watchUpdatedAt: 1_000,
            phone: .init(position: 0, updatedAt: 5_000)
        )
        #expect(newerPhoneZero.source == .watch)
        #expect(newerPhoneZero.position == 300)

        let bothZero = Resolver.resolve(watchPosition: 0, watchUpdatedAt: 0, phone: .init(position: 0, updatedAt: 5_000))
        #expect(bothZero.source == .none)
        #expect(bothZero.position == 0)
    }

    @Test
    func noPhoneEntry_usesWatch() {
        let r = Resolver.resolve(watchPosition: 250, watchUpdatedAt: 1_000, phone: nil)
        #expect(r.source == .watch)
        #expect(r.position == 250)
    }

    @Test
    func newestPhonePosition_prefersNewestAcrossLists_andDatedOverUndated() {
        let id = UUID()
        let other = UUID()
        let entries: [[String: Any]] = [
            ["id": id.uuidString, "contentType": "podcastEpisode", "position": 100.0, "positionUpdatedAt": 1_000.0],
            ["id": other.uuidString, "contentType": "podcastEpisode", "position": 999.0, "positionUpdatedAt": 9_000.0],
            ["id": id.uuidString, "contentType": "podcastEpisode", "position": 400.0, "positionUpdatedAt": 3_000.0],
            ["id": id.uuidString, "contentType": "podcastEpisode", "position": 800.0] // undated (older On Deck payload)
        ]
        let best = Resolver.newestPhonePosition(for: id, in: entries)
        #expect(best == .init(position: 400, updatedAt: 3_000))

        let undatedOnly = Resolver.newestPhonePosition(for: id, in: [entries[3]])
        #expect(undatedOnly == .init(position: 800, updatedAt: 0))

        #expect(Resolver.newestPhonePosition(for: UUID(), in: entries) == nil)
    }

    // MARK: - UserDefaults wrapper

    private func isolatedDefaults() -> (UserDefaults, String) {
        let name = "WatchEpisodeStartPositionTests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test
    func resolveAndPersist_phoneWinsWritesPositionAndTimestamp() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID()
        defaults.set(100.0, forKey: Resolver.positionKey(id))
        defaults.set(1_000.0, forKey: Resolver.updatedAtKey(id))

        let r = Resolver.resolveAndPersist(for: id, phoneEntries: [
            ["id": id.uuidString, "contentType": "podcastEpisode", "position": 600.0, "positionUpdatedAt": 2_000.0]
        ], defaults: defaults)

        #expect(r.source == .phone)
        #expect(defaults.double(forKey: Resolver.positionKey(id)) == 600)
        #expect(defaults.double(forKey: Resolver.updatedAtKey(id)) == 2_000)
    }

    @Test
    func resolveAndPersist_watchWinsLeavesStoredValuesAlone() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID()
        defaults.set(700.0, forKey: Resolver.positionKey(id))
        defaults.set(3_000.0, forKey: Resolver.updatedAtKey(id))

        let r = Resolver.resolveAndPersist(for: id, phoneEntries: [
            ["id": id.uuidString, "contentType": "podcastEpisode", "position": 600.0, "positionUpdatedAt": 2_000.0]
        ], defaults: defaults)

        #expect(r.source == .watch)
        #expect(defaults.double(forKey: Resolver.positionKey(id)) == 700)
        #expect(defaults.double(forKey: Resolver.updatedAtKey(id)) == 3_000)
    }

    @Test
    func resolveAndPersist_phoneZeroNeverWritesZero() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID()
        defaults.set(300.0, forKey: Resolver.positionKey(id))
        defaults.set(1_000.0, forKey: Resolver.updatedAtKey(id))

        _ = Resolver.resolveAndPersist(for: id, phoneEntries: [
            ["id": id.uuidString, "contentType": "podcastEpisode", "position": 0.0, "positionUpdatedAt": 9_000.0]
        ], defaults: defaults)

        #expect(defaults.double(forKey: Resolver.positionKey(id)) == 300)
    }

    // MARK: - Taps and lists (view model)

    private func documentsDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    @MainActor
    private func setUpEpisode(id: UUID, title: String = "Episode") throws {
        UserDefaults.standard.set(
            ["title": title, "podcastTitle": "Podcast", "podcastId": UUID().uuidString, "duration": 1800.0],
            forKey: "local_episode_meta_\(id.uuidString)"
        )
        try Data(repeating: 0x1, count: 4).write(
            to: documentsDirectory().appendingPathComponent("episode_\(id.uuidString).m4a"),
            options: .atomic
        )
        WatchAudioManager.shared.invalidateEpisodeFileCache()
    }

    @MainActor
    private func tearDownEpisode(id: UUID) {
        WatchAudioManager.shared.unload()
        for key in ["local_episode_meta_", "episode_position_", "episode_position_updated_", "episode_played_"] {
            UserDefaults.standard.removeObject(forKey: key + id.uuidString)
        }
        UserDefaults.standard.removeObject(forKey: "iphone_continue_listening")
        UserDefaults.standard.removeObject(forKey: "iphone_on_deck")
        try? FileManager.default.removeItem(at: documentsDirectory().appendingPathComponent("episode_\(id.uuidString).m4a"))
        WatchAudioManager.shared.invalidateEpisodeFileCache()
    }

    @Test @MainActor
    func continueListeningTap_playsPhoneListedEpisodeWithoutWatchStoredPosition() async throws {
        let id = UUID()
        defer { tearDownEpisode(id: id) }
        try setUpEpisode(id: id)
        let now = Date().timeIntervalSince1970
        UserDefaults.standard.set([
            ["id": id.uuidString, "contentType": "podcastEpisode", "title": "Phone Title",
             "position": 600.0, "duration": 1800.0, "positionUpdatedAt": now]
        ], forKey: "iphone_continue_listening")

        let vm = WatchViewModel()
        let item = try #require(vm.loadContinueListeningItems().first { $0.contentID == id })
        #expect(item.position == 600)

        // The Watch has no stored position for this episode at all.
        #expect(UserDefaults.standard.object(forKey: "episode_position_\(id.uuidString)") == nil)

        let started = vm.playContinueListeningItem(item)

        #expect(started)
        #expect(vm.currentEpisode?.id == id)
        #expect(vm.currentEpisode?.currentTime == 600)
        // The player reads its start position from the Watch's key.
        #expect(UserDefaults.standard.double(forKey: "episode_position_\(id.uuidString)") == 600)
    }

    @Test @MainActor
    func buildPlayableEpisode_usesResolvedPositionAndLocalMetadata() async throws {
        let id = UUID()
        defer { tearDownEpisode(id: id) }
        try setUpEpisode(id: id, title: "Local Title")
        let now = Date().timeIntervalSince1970
        UserDefaults.standard.set(100.0, forKey: "episode_position_\(id.uuidString)")
        UserDefaults.standard.set(now - 500, forKey: "episode_position_updated_\(id.uuidString)")
        UserDefaults.standard.set([
            ["id": id.uuidString, "contentType": "podcastEpisode", "position": 450.0, "positionUpdatedAt": now]
        ], forKey: "iphone_on_deck")

        let vm = WatchViewModel()
        let episode = vm.buildPlayableEpisode(episodeId: id)

        #expect(episode.title == "Local Title")
        #expect(episode.duration == 1800)
        #expect(episode.currentTime == 450) // phone (On Deck entry) is newer
    }

    @Test @MainActor
    func localOnDeck_usesNewerWinsInsteadOfMax() async throws {
        let id = UUID()
        defer { tearDownEpisode(id: id) }
        try setUpEpisode(id: id)
        let now = Date().timeIntervalSince1970
        // Watch is newer than the phone and further behind: newer must win over max.
        UserDefaults.standard.set(200.0, forKey: "episode_position_\(id.uuidString)")
        UserDefaults.standard.set(now, forKey: "episode_position_updated_\(id.uuidString)")
        UserDefaults.standard.set([
            ["id": id.uuidString, "contentType": "podcastEpisode", "position": 900.0,
             "duration": 1800.0, "positionUpdatedAt": now - 1_000]
        ], forKey: "iphone_on_deck")

        let vm = WatchViewModel()
        let item = try #require(vm.loadLocalOnDeckItems().first { $0.id == id })
        #expect(item.currentTime == 200)
    }

    // MARK: - Starting state

    @Test @MainActor
    func episodeAutoplay_setsStartingState_pauseAndUnloadClearIt() async throws {
        let id = UUID()
        defer { tearDownEpisode(id: id) }
        try setUpEpisode(id: id)
        let manager = WatchAudioManager.shared
        let episode = WatchEpisode(id: id, podcastId: UUID(), title: "Episode", duration: 1800)
        let url = documentsDirectory().appendingPathComponent("episode_\(id.uuidString).m4a")

        manager.loadEpisode(episode: episode, fileURL: url)
        #expect(manager.isStartingPlayback)

        manager.pause()
        #expect(!manager.isStartingPlayback)

        manager.loadEpisode(episode: episode, fileURL: url)
        #expect(manager.isStartingPlayback)
        manager.unload()
        #expect(!manager.isStartingPlayback)
    }

    @Test
    func nonSpeakerOutput_requiredBeforeSelfResuming() {
        #expect(!WatchAudioManager.hasNonSpeakerOutput([]))
        #expect(!WatchAudioManager.hasNonSpeakerOutput([.builtInSpeaker]))
        #expect(WatchAudioManager.hasNonSpeakerOutput([.bluetoothA2DP]))
        #expect(WatchAudioManager.hasNonSpeakerOutput([.builtInSpeaker, .bluetoothLE]))
    }

    // MARK: - Audiobooks

    @Test
    func audiobook_phoneNewer_adoptsPhonePosition_ignoresEpisodeEntries() {
        let id = UUID()
        let suite = "audiobook-start-\(id.uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(100.0, forKey: "position_\(id.uuidString)")
        defaults.set(1_000.0, forKey: "position_updated_\(id.uuidString)")
        let entries: [[String: Any]] = [
            ["id": id.uuidString, "contentType": "podcastEpisode", "position": 9_999.0, "positionUpdatedAt": 9_000.0],
            ["id": id.uuidString, "contentType": "audiobook", "position": 4_200.0, "positionUpdatedAt": 2_000.0]
        ]

        let r = Resolver.resolveAndPersistAudiobook(for: id, phoneEntries: entries, defaults: defaults)
        #expect(r.source == .phone)
        #expect(r.position == 4_200)
        #expect(defaults.double(forKey: "position_\(id.uuidString)") == 4_200)
        #expect(defaults.double(forKey: "position_updated_\(id.uuidString)") == 2_000)
    }

    @Test
    func audiobook_watchNewer_keepsWatchPosition() {
        let id = UUID()
        let suite = "audiobook-start-\(id.uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(5_000.0, forKey: "position_\(id.uuidString)")
        defaults.set(3_000.0, forKey: "position_updated_\(id.uuidString)")
        let entries: [[String: Any]] = [
            ["id": id.uuidString, "contentType": "audiobook", "position": 4_200.0, "positionUpdatedAt": 2_000.0]
        ]

        let r = Resolver.resolveAndPersistAudiobook(for: id, phoneEntries: entries, defaults: defaults)
        #expect(r.source == .watch)
        #expect(defaults.double(forKey: "position_\(id.uuidString)") == 5_000)
        #expect(defaults.double(forKey: "position_updated_\(id.uuidString)") == 3_000)
    }
}
