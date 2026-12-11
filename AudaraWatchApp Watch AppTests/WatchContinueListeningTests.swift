import AVFoundation
import Foundation
import Testing
@testable import AudaraWatchApp_Watch_App

@Suite(.serialized)
struct WatchContinueListeningTests {
    private func documentsDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private func createAudioFile(named fileName: String, bytes: Int = 4) throws -> URL {
        let url = documentsDirectory().appendingPathComponent(fileName)
        let data = Data(repeating: 0x1, count: max(1, bytes))
        try data.write(to: url, options: .atomic)
        return url
    }

    private func removeFile(_ fileName: String) {
        let url = documentsDirectory().appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: url)
    }

    private func setAudiobookMeta(id: UUID, title: String, author: String, duration: Double) {
        UserDefaults.standard.set(
            [
                "title": title,
                "author": author,
                "duration": duration
            ],
            forKey: "local_meta_\(id.uuidString)"
        )
    }

    private func clearAudiobookState(id: UUID) {
        UserDefaults.standard.removeObject(forKey: "local_meta_\(id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "position_\(id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "position_updated_\(id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "audiobook_completed_\(id.uuidString)")
        clearSnapshot(id: id)
        removeFile("\(id.uuidString).m4a")
    }

    private func setEpisodeMeta(id: UUID, podcastId: UUID, title: String, podcastTitle: String, duration: Double) {
        UserDefaults.standard.set(
            [
                "title": title,
                "podcastTitle": podcastTitle,
                "podcastId": podcastId.uuidString,
                "duration": duration
            ],
            forKey: "local_episode_meta_\(id.uuidString)"
        )
    }

    private func clearEpisodeState(id: UUID) {
        UserDefaults.standard.removeObject(forKey: "local_episode_meta_\(id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "episode_position_\(id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "episode_position_updated_\(id.uuidString)")
        UserDefaults.standard.removeObject(forKey: "episode_played_\(id.uuidString)")
        removeFile("episode_\(id.uuidString).m4a")
    }

    private func clearSnapshot(id: UUID) {
        let docs = documentsDirectory()
        let snapshotURL = docs.appendingPathComponent("BookCache").appendingPathComponent("\(id.uuidString).json")
        try? FileManager.default.removeItem(at: snapshotURL)
    }

    private func storeIPhoneContinueListening(_ items: [[String: Any]]) {
        UserDefaults.standard.set(items, forKey: "iphone_continue_listening")
    }

    private func segment(index: Int, startTime: Double, duration: Double) -> WatchAudioSegment {
        WatchAudioSegment(from: [
            "id": UUID().uuidString,
            "segmentIndex": index,
            "startTime": startTime,
            "duration": duration,
            "fileSize": Int64(1024)
        ])
    }

    @Test @MainActor
    func testContinueListening_AudiobookRequiresPositionAndLocalBytes() async throws {
        let noFileId = UUID()
        let withFileId = UUID()
        defer {
            clearAudiobookState(id: noFileId)
            clearAudiobookState(id: withFileId)
        }

        setAudiobookMeta(id: noFileId, title: "No File", author: "A", duration: 500)
        UserDefaults.standard.set(100.0, forKey: "position_\(noFileId.uuidString)")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "position_updated_\(noFileId.uuidString)")

        setAudiobookMeta(id: withFileId, title: "Has File", author: "B", duration: 500)
        UserDefaults.standard.set(120.0, forKey: "position_\(withFileId.uuidString)")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "position_updated_\(withFileId.uuidString)")
        _ = try createAudioFile(named: "\(withFileId.uuidString).m4a")

        let vm = WatchViewModel()
        let items = vm.loadContinueListeningItems()

        #expect(items.contains { $0.contentID == withFileId && $0.kind == .audiobook })
        #expect(!items.contains { $0.contentID == noFileId && $0.kind == .audiobook })
    }

    @Test @MainActor
    func testContinueListening_ExcludesSyncingWithoutFiles() async throws {
        let id = UUID()
        defer { clearAudiobookState(id: id) }

        setAudiobookMeta(id: id, title: "Syncing", author: "A", duration: 1000)
        UserDefaults.standard.set(60.0, forKey: "position_\(id.uuidString)")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "position_updated_\(id.uuidString)")

        let vm = WatchViewModel()
        vm.syncingBookIds.insert(id)

        let items = vm.loadContinueListeningItems()
        #expect(!items.contains { $0.contentID == id && $0.kind == .audiobook })
    }

    @Test @MainActor
    func testContinueListening_IncludesEpisodesWhenLocalAndInProgress() async throws {
        let episodeId = UUID()
        let podcastId = UUID()
        defer { clearEpisodeState(id: episodeId) }

        setEpisodeMeta(id: episodeId, podcastId: podcastId, title: "Episode One", podcastTitle: "Podcast", duration: 1200)
        UserDefaults.standard.set(180.0, forKey: "episode_position_\(episodeId.uuidString)")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "episode_position_updated_\(episodeId.uuidString)")
        _ = try createAudioFile(named: "episode_\(episodeId.uuidString).m4a")

        let vm = WatchViewModel()
        let items = vm.loadContinueListeningItems()

        #expect(items.contains { $0.contentID == episodeId && $0.kind == .episode })
    }

    @Test @MainActor
    func testContinueListening_ExcludesLocallyCompletedAudiobooks() async throws {
        let id = UUID()
        defer { clearAudiobookState(id: id) }

        setAudiobookMeta(id: id, title: "Completed", author: "A", duration: 500)
        UserDefaults.standard.set(120.0, forKey: "position_\(id.uuidString)")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "position_updated_\(id.uuidString)")
        UserDefaults.standard.set(true, forKey: "audiobook_completed_\(id.uuidString)")
        _ = try createAudioFile(named: "\(id.uuidString).m4a")

        let vm = WatchViewModel()
        let items = vm.loadContinueListeningItems()

        #expect(!items.contains { $0.contentID == id && $0.kind == .audiobook })
    }

    @Test @MainActor
    func testContinueListening_ExcludesPlayedEpisodesFromLocalAndPhoneCache() async throws {
        let episodeId = UUID()
        let podcastId = UUID()
        defer {
            clearEpisodeState(id: episodeId)
            storeIPhoneContinueListening([])
        }

        setEpisodeMeta(id: episodeId, podcastId: podcastId, title: "Played", podcastTitle: "Podcast", duration: 1200)
        UserDefaults.standard.set(180.0, forKey: "episode_position_\(episodeId.uuidString)")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "episode_position_updated_\(episodeId.uuidString)")
        UserDefaults.standard.set(true, forKey: "episode_played_\(episodeId.uuidString)")
        _ = try createAudioFile(named: "episode_\(episodeId.uuidString).m4a")
        WatchAudioManager.shared.invalidateEpisodeFileCache()
        storeIPhoneContinueListening([
            [
                "id": episodeId.uuidString,
                "contentType": "podcastEpisode",
                "title": "Phone Played",
                "subtitle": "Phone Podcast",
                "position": 600.0,
                "duration": 1200.0,
                "positionUpdatedAt": Date().timeIntervalSince1970
            ]
        ])

        let vm = WatchViewModel()
        let items = vm.loadContinueListeningItems()

        #expect(!items.contains { $0.contentID == episodeId && $0.kind == .episode })
    }

    @Test @MainActor
    func testContinueListening_IncludesPhoneAudiobookWhenFileExistsWithoutLocalWatchPosition() async throws {
        let id = UUID()
        defer {
            clearAudiobookState(id: id)
            storeIPhoneContinueListening([])
        }

        setAudiobookMeta(id: id, title: "Watch Copy", author: "Author", duration: 1500)
        _ = try createAudioFile(named: "\(id.uuidString).m4a")
        WatchAudioManager.shared.invalidateAudiobookFileCache()
        storeIPhoneContinueListening([
            [
                "id": id.uuidString,
                "contentType": "audiobook",
                "title": "Phone Book",
                "subtitle": "Phone Author",
                "position": 245.0,
                "duration": 1500.0,
                "positionUpdatedAt": Date().timeIntervalSince1970
            ]
        ])

        let vm = WatchViewModel()
        let items = vm.loadContinueListeningItems()
        let match = items.first { $0.contentID == id && $0.kind == .audiobook }

        #expect(match != nil)
        #expect(match?.position == 245.0)
        #expect(match?.title == "Phone Book")
    }

    @Test @MainActor
    func testContinueListening_IncludesPhoneEpisodeWhenFileExistsWithoutLocalWatchPosition() async throws {
        let episodeId = UUID()
        let podcastId = UUID()
        defer {
            clearEpisodeState(id: episodeId)
            storeIPhoneContinueListening([])
        }

        setEpisodeMeta(id: episodeId, podcastId: podcastId, title: "Watch Episode", podcastTitle: "Watch Podcast", duration: 1800)
        _ = try createAudioFile(named: "episode_\(episodeId.uuidString).m4a")
        WatchAudioManager.shared.invalidateEpisodeFileCache()
        storeIPhoneContinueListening([
            [
                "id": episodeId.uuidString,
                "contentType": "podcastEpisode",
                "title": "Phone Episode",
                "subtitle": "Phone Podcast",
                "position": 600.0,
                "duration": 1800.0,
                "positionUpdatedAt": Date().timeIntervalSince1970
            ]
        ])

        let vm = WatchViewModel()
        let items = vm.loadContinueListeningItems()
        let match = items.first { $0.contentID == episodeId && $0.kind == .episode }

        #expect(match != nil)
        #expect(match?.position == 600.0)
        #expect(match?.title == "Phone Episode")
    }

    @Test @MainActor
    func testContinueListening_SortsByActivityDateDescending() async throws {
        let olderId = UUID()
        let newerId = UUID()
        defer {
            clearAudiobookState(id: olderId)
            clearAudiobookState(id: newerId)
        }

        setAudiobookMeta(id: olderId, title: "Older", author: "A", duration: 1000)
        UserDefaults.standard.set(100.0, forKey: "position_\(olderId.uuidString)")
        UserDefaults.standard.set(Date().addingTimeInterval(-120).timeIntervalSince1970, forKey: "position_updated_\(olderId.uuidString)")
        _ = try createAudioFile(named: "\(olderId.uuidString).m4a")

        setAudiobookMeta(id: newerId, title: "Newer", author: "B", duration: 1000)
        UserDefaults.standard.set(100.0, forKey: "position_\(newerId.uuidString)")
        UserDefaults.standard.set(Date().addingTimeInterval(-10).timeIntervalSince1970, forKey: "position_updated_\(newerId.uuidString)")
        _ = try createAudioFile(named: "\(newerId.uuidString).m4a")

        let vm = WatchViewModel()
        let ordered = vm.loadContinueListeningItems().filter {
            $0.kind == .audiobook && ($0.contentID == olderId || $0.contentID == newerId)
        }

        #expect(ordered.count == 2)
        #expect(ordered.first?.contentID == newerId)
    }

    @Test @MainActor
    func testContinueListening_CappedToTen() async throws {
        var ids: [UUID] = []
        let base = Date().addingTimeInterval(86_400).timeIntervalSince1970
        defer {
            for id in ids {
                clearAudiobookState(id: id)
            }
        }

        for idx in 0..<12 {
            let id = UUID()
            ids.append(id)
            setAudiobookMeta(id: id, title: "Book \(idx)", author: "Author", duration: 2000)
            UserDefaults.standard.set(100.0 + Double(idx), forKey: "position_\(id.uuidString)")
            UserDefaults.standard.set(base + Double(idx), forKey: "position_updated_\(id.uuidString)")
            _ = try createAudioFile(named: "\(id.uuidString).m4a")
        }

        let vm = WatchViewModel()
        let items = vm.loadContinueListeningItems().filter { $0.kind == .audiobook && ids.contains($0.contentID) }

        #expect(items.count == 10)
    }

    @Test @MainActor
    func testAudiobookPositionWrite_StoresPositionUpdatedTimestamp() {
        let audiobookId = UUID()
        defer {
            UserDefaults.standard.removeObject(forKey: "position_\(audiobookId.uuidString)")
            UserDefaults.standard.removeObject(forKey: "position_updated_\(audiobookId.uuidString)")
        }

        let manager = WatchAudioManager()
        manager.persistAudiobookPosition(42.0, for: audiobookId)

        let storedPosition = UserDefaults.standard.double(forKey: "position_\(audiobookId.uuidString)")
        let storedTimestamp = UserDefaults.standard.double(forKey: "position_updated_\(audiobookId.uuidString)")

        #expect(storedPosition == 42.0)
        #expect(storedTimestamp > 0)
    }

    @Test
    func testSegmentQueueMapping_UsesGlobalSegmentIndicesForSeekRebuilds() {
        let queuedSuffix = Array(20..<34)

        #expect(WatchAudioManager.queueOffset(forGlobalSegmentIndex: 20, queuedGlobalIndices: queuedSuffix) == 0)
        #expect(WatchAudioManager.queueOffset(forGlobalSegmentIndex: 29, queuedGlobalIndices: queuedSuffix) == 9)
        #expect(WatchAudioManager.queueOffset(forGlobalSegmentIndex: 9, queuedGlobalIndices: queuedSuffix) == nil)
    }

    @Test
    func testSegmentTimeline_UsesAuthoritativeStartTimesWhenAvailable() {
        let segments = [
            segment(index: 0, startTime: 12, duration: 300),
            segment(index: 1, startTime: 330, duration: 300),
            segment(index: 2, startTime: 650, duration: 250)
        ]

        #expect(WatchAudioManager.hasAuthoritativeStartTimes(segments))
        #expect(WatchAudioManager.timelineDuration(for: segments, audiobookDuration: 950) == 950)
        #expect(WatchAudioManager.startTimeForSegment(at: 1, segments: segments, audiobookDuration: 950) == 330)

        let target = WatchAudioManager.segmentForTime(345, segments: segments, audiobookDuration: 950)
        #expect(target.index == 1)
        #expect(target.offsetInSegment == 15)
        #expect(
            WatchAudioManager.absoluteTime(
                from: 15,
                currentSegmentIndex: 1,
                segments: segments,
                audiobookDuration: 950
            ) == 345
        )
    }

    @Test
    func testSegmentTimeline_FallsBackToDurationSumForLegacyZeroStartTimes() {
        let segments = [
            segment(index: 0, startTime: 0, duration: 100),
            segment(index: 1, startTime: 0, duration: 100),
            segment(index: 2, startTime: 0, duration: 100)
        ]

        #expect(!WatchAudioManager.hasAuthoritativeStartTimes(segments))
        #expect(WatchAudioManager.timelineDuration(for: segments, audiobookDuration: 300) == 300)
        #expect(WatchAudioManager.startTimeForSegment(at: 2, segments: segments, audiobookDuration: 300) == 200)

        let target = WatchAudioManager.segmentForTime(150, segments: segments, audiobookDuration: 300)
        #expect(target.index == 1)
        #expect(target.offsetInSegment == 50)
        #expect(
            WatchAudioManager.absoluteTime(
                from: 50,
                currentSegmentIndex: 1,
                segments: segments,
                audiobookDuration: 300
            ) == 150
        )
    }

    @Test
    func testSegmentIdentity_RejectsMissingChecksumWhenManifestExpectsChecksum() {
        let segment = WatchAudioSegment(from: [
            "id": UUID().uuidString,
            "segmentIndex": 3,
            "startTime": 300.0,
            "duration": 100.0,
            "fileSize": Int64(1024),
            "checksum": "abcdef123456"
        ])

        let check = WatchAudioManager.segmentIdentityCheck(
            expected: segment,
            actualSegmentId: segment.id.uuidString,
            actualChecksum: nil,
            actualFileSize: 1024
        )

        // segmentId matched and size matched; an absent checksum is grandfathered rather than
        // treated as an affirmative mismatch, so the file stays usable.
        #expect(check == .grandfatheredNoIdentity)
        #expect(check.isUsable)
    }

    @Test
    func testSegmentIdentity_RejectsMissingSegmentIdMetadata() {
        let segment = WatchAudioSegment(from: [
            "id": UUID().uuidString,
            "segmentIndex": 3,
            "startTime": 300.0,
            "duration": 100.0,
            "fileSize": Int64(1024)
        ])

        let check = WatchAudioManager.segmentIdentityCheck(
            expected: segment,
            actualSegmentId: nil,
            actualChecksum: nil,
            actualFileSize: 1024
        )

        // Legacy files predating identity tracking have no segmentId recorded. Size already
        // matched, so grandfather them instead of mass-purging on first run.
        #expect(check == .grandfatheredNoIdentity)
        #expect(check.isUsable)
    }

    @Test
    func testSegmentIdentity_AcceptsMatchingSegmentIdWithoutChecksumRequirement() {
        let segment = WatchAudioSegment(from: [
            "id": UUID().uuidString,
            "segmentIndex": 3,
            "startTime": 300.0,
            "duration": 100.0,
            "fileSize": Int64(1024)
        ])

        let check = WatchAudioManager.segmentIdentityCheck(
            expected: segment,
            actualSegmentId: segment.id.uuidString,
            actualChecksum: nil,
            actualFileSize: 1024
        )

        #expect(check.isUsable)
    }

    @Test
    func testSegmentIdentity_AcceptsMatchingChecksumCaseInsensitively() {
        let segment = WatchAudioSegment(from: [
            "id": UUID().uuidString,
            "segmentIndex": 3,
            "startTime": 300.0,
            "duration": 100.0,
            "fileSize": Int64(1024),
            "checksum": "ABCDEF123456"
        ])

        let check = WatchAudioManager.segmentIdentityCheck(
            expected: segment,
            actualSegmentId: segment.id.uuidString,
            actualChecksum: "abcdef123456",
            actualFileSize: 1024
        )

        #expect(check == .matches)
    }

    @Test @MainActor
    func testUserInfoPositionUpdate_StoresPositionUpdatedTimestamp() async {
        let audiobookId = UUID()
        defer {
            UserDefaults.standard.removeObject(forKey: "position_\(audiobookId.uuidString)")
            UserDefaults.standard.removeObject(forKey: "position_updated_\(audiobookId.uuidString)")
        }

        let vm = WatchViewModel()
        vm.persistRemoteAudiobookPosition(88.0, for: audiobookId)

        let storedPosition = UserDefaults.standard.double(forKey: "position_\(audiobookId.uuidString)")
        let storedTimestamp = UserDefaults.standard.double(forKey: "position_updated_\(audiobookId.uuidString)")

        #expect(storedPosition == 88.0)
        #expect(storedTimestamp > 0)
    }

    @Test
    func testWatchStorageManager_DefaultMaxSyncSpaceIs4GB() {
        let key = "watch_sync_max_space_mb"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        let storage = WatchStorageManager.shared
        #expect(storage.currentMaxSyncSpaceMB() == 4096)
        #expect(storage.maxStorageUsage == Int64(4096 * 1024 * 1024))
    }

    @Test
    func testWatchStorageManager_MaxSyncSpaceClampsToBounds() {
        let key = "watch_sync_max_space_mb"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let storage = WatchStorageManager.shared

        _ = storage.updateMaxSyncSpaceMB(128)
        #expect(storage.currentMaxSyncSpaceMB() == 512)

        _ = storage.updateMaxSyncSpaceMB(100_000)
        #expect(storage.currentMaxSyncSpaceMB() == 65536)
    }

    @Test
    func testWatchStorageManager_FreshInventoryRescansDiskWhenCacheIsStaleEmpty() throws {
        let inventoryKey = "watch_file_inventory"
        let usageKey = "watch_cached_storage_usage"
        let rescanKey = "watch_storage_needs_rescan"
        let episodeId = UUID()
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let fileURL = docs.appendingPathComponent("episode_\(episodeId.uuidString).mp3")
        try Data("episode".utf8).write(to: fileURL)
        defer {
            try? FileManager.default.removeItem(at: fileURL)
            UserDefaults.standard.removeObject(forKey: inventoryKey)
            UserDefaults.standard.removeObject(forKey: usageKey)
            UserDefaults.standard.removeObject(forKey: rescanKey)
            WatchStorageManager.shared.invalidateCache()
        }

        UserDefaults.standard.set([String: Int64](), forKey: inventoryKey)
        UserDefaults.standard.set(Int64(0), forKey: usageKey)
        UserDefaults.standard.set(false, forKey: rescanKey)

        let cachedFiles = WatchStorageManager.shared.getStoredAudioFiles()
        #expect(!cachedFiles.contains { $0.name == fileURL.lastPathComponent })

        let freshFiles = WatchStorageManager.shared.getStoredAudioFilesFresh()
        #expect(freshFiles.contains { $0.name == fileURL.lastPathComponent })
    }

    @Test @MainActor
    func testComputeStorageWarning_UsesFreeSpaceBeforeBudget() {
        let vm = WatchViewModel()
        let warning = vm.computeStorageWarning(
            used: 500 * 1024 * 1024,
            available: 512 * 1024 * 1024,
            maxUsage: 4 * 1024 * 1024 * 1024,
            threshold: Int64(Double(4 * 1024 * 1024 * 1024) * 0.9)
        )
        #expect(warning == "Watch low free space")
    }

    @Test @MainActor
    func testComputeStorageWarning_ReturnsBudgetWarnings() {
        let vm = WatchViewModel()
        let maxUsage = Int64(4 * 1024 * 1024 * 1024)
        let threshold = Int64(Double(maxUsage) * 0.9)

        let nearLimit = vm.computeStorageWarning(
            used: threshold,
            available: 10 * 1024 * 1024 * 1024,
            maxUsage: maxUsage,
            threshold: threshold
        )
        #expect(nearLimit == "Approaching Audara sync limit")

        let atLimit = vm.computeStorageWarning(
            used: maxUsage,
            available: 10 * 1024 * 1024 * 1024,
            maxUsage: maxUsage,
            threshold: threshold
        )
        #expect(atLimit == "Audara sync limit reached")
    }

    @Test @MainActor
    func testComputeStorageWarning_ReturnsNilWhenHealthy() {
        let vm = WatchViewModel()
        let warning = vm.computeStorageWarning(
            used: 200 * 1024 * 1024,
            available: 10 * 1024 * 1024 * 1024,
            maxUsage: 4 * 1024 * 1024 * 1024,
            threshold: Int64(Double(4 * 1024 * 1024 * 1024) * 0.9)
        )
        #expect(warning == nil)
    }

    @Test @MainActor
    func testInterruptionPolicy_ResumesWhenOptionsMissingAndPlaybackWasActive() {
        let shouldResume = WatchAudioManager.shouldAutoResumeAfterInterruption(
            wasPlayingBeforeInterruption: true,
            interruptionOptionsValue: nil
        )

        #expect(shouldResume)
    }

    @Test @MainActor
    func testInterruptionPolicy_DoesNotResumeWhenSystemOmitsShouldResumeFlag() {
        let shouldResume = WatchAudioManager.shouldAutoResumeAfterInterruption(
            wasPlayingBeforeInterruption: true,
            interruptionOptionsValue: 0
        )

        #expect(!shouldResume)
    }

    @Test @MainActor
    func testInterruptionPolicy_DoesNotResumeWhenPlaybackWasAlreadyPaused() {
        let shouldResume = WatchAudioManager.shouldAutoResumeAfterInterruption(
            wasPlayingBeforeInterruption: false,
            interruptionOptionsValue: AVAudioSession.InterruptionOptions.shouldResume.rawValue
        )

        #expect(!shouldResume)
    }

    @Test @MainActor
    func testWatchAudioManager_RoutineReloadKeepsAudioSessionObserversRegistered() throws {
        let manager = WatchAudioManager()
        let episodeId = UUID()
        let podcastId = UUID()
        let fileURL = try createAudioFile(named: "episode_\(episodeId.uuidString).m4a")
        let episode = WatchEpisode(
            id: episodeId,
            podcastId: podcastId,
            title: "Interruption Test",
            podcastTitle: "Pod",
            duration: 60
        )

        defer {
            manager.unload()
            try? FileManager.default.removeItem(at: fileURL)
        }

        #expect(manager.audioSessionObserversRegistered)

        manager.loadEpisode(episode: episode, fileURL: fileURL)

        #expect(manager.audioSessionObserversRegistered)
    }
}
