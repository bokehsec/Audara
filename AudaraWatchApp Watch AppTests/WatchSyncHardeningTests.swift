import Testing
import Foundation
@testable import AudaraWatchApp_Watch_App

// Serialized: these tests share process-global state — `WatchStorageManager.shared`'s
// UserDefaults-backed file inventory and identity maps, and the on-disk snapshot cache.
// Running them in parallel lets one test's rescan drop another's just-recorded identity.
// `WatchContinueListeningTests` is serialized for the same reason.
@Suite(.serialized)
struct WatchSyncHardeningTests {
    private func snapshotURL(for id: UUID) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("BookCache").appendingPathComponent("\(id.uuidString).json")
    }

    @Test
    func testWatchPersistenceManager_SaveSnapshotRoundTripsBook() {
        let id = UUID()
        let book = WatchAudiobook(id: id, title: "Book", author: "Author", duration: 300)
        defer { try? FileManager.default.removeItem(at: snapshotURL(for: id)) }

        WatchPersistenceManager.shared.saveSnapshot(book)
        let loaded = WatchPersistenceManager.shared.loadSnapshot(id: id)

        #expect(loaded?.id == id)
        #expect(loaded?.title == "Book")
        #expect(loaded?.author == "Author")
    }

    @Test @MainActor
    func testAudiobookUpdateWithoutBookmarkPayloadPreservesExistingBookmarks() async {
        let id = UUID()
        defer { try? FileManager.default.removeItem(at: snapshotURL(for: id)) }
        let existingBookmark = WatchBookmark(title: "Existing", position: 42)
        let viewModel = WatchViewModel()
        viewModel.currentAudiobook = WatchAudiobook(
            id: id,
            title: "Book",
            author: "Author",
            duration: 300,
            bookmarks: [existingBookmark]
        )

        let incoming = WatchAudiobook(from: [
            "id": id.uuidString,
            "title": "Book",
            "author": "Author",
            "duration": 300.0
        ])
        viewModel.processAudiobookUpdate(incoming, from: [:])
        await waitForAudiobookUpdate()

        #expect(viewModel.currentAudiobook?.bookmarks == [existingBookmark])
    }

    @Test @MainActor
    func testAudiobookUpdateWithEmptyBookmarkPayloadClearsExistingBookmarks() async {
        let id = UUID()
        defer { try? FileManager.default.removeItem(at: snapshotURL(for: id)) }
        let viewModel = WatchViewModel()
        viewModel.currentAudiobook = WatchAudiobook(
            id: id,
            title: "Book",
            author: "Author",
            duration: 300,
            bookmarks: [WatchBookmark(title: "Existing", position: 42)]
        )

        let incoming = WatchAudiobook(from: [
            "id": id.uuidString,
            "title": "Book",
            "author": "Author",
            "duration": 300.0,
            "bookmarks": [] as [[String: Any]]
        ])
        viewModel.processAudiobookUpdate(incoming, from: [:])
        await waitForAudiobookUpdate()

        #expect(viewModel.currentAudiobook?.bookmarks.isEmpty == true)
        // The snapshot is written asynchronously; under a loaded parallel test run it can take
        // longer than the fixed wait above, so poll for it instead of failing on timing.
        let persisted = await waitForSnapshot(id: id) { $0.hasBookmarkPayload }
        #expect(persisted?.hasBookmarkPayload == true)
        #expect(persisted?.bookmarks.isEmpty == true)
    }

    @Test @MainActor
    func testAudiobookUpdateWithBookmarkPayloadReplacesExistingBookmarks() async {
        let id = UUID()
        defer { try? FileManager.default.removeItem(at: snapshotURL(for: id)) }
        let incomingBookmarkID = UUID()
        let viewModel = WatchViewModel()
        viewModel.currentAudiobook = WatchAudiobook(
            id: id,
            title: "Book",
            author: "Author",
            duration: 300,
            bookmarks: [WatchBookmark(title: "Existing", position: 42)]
        )

        let incoming = WatchAudiobook(from: [
            "id": id.uuidString,
            "title": "Book",
            "author": "Author",
            "duration": 300.0,
            "bookmarks": [[
                "id": incomingBookmarkID.uuidString,
                "title": "Incoming",
                "note": "Note",
                "position": 99.0,
                "createdDate": 1234.0
            ]]
        ])
        viewModel.processAudiobookUpdate(incoming, from: [:])
        await waitForAudiobookUpdate()

        #expect(viewModel.currentAudiobook?.bookmarks.count == 1)
        #expect(viewModel.currentAudiobook?.bookmarks.first?.id == incomingBookmarkID)
        #expect(viewModel.currentAudiobook?.bookmarks.first?.title == "Incoming")
    }

    @Test @MainActor
    func testSyncTitle_UsesEpisodeMetadataBeforeFallback() {
        let episodeId = UUID()
        let key = "local_episode_meta_\(episodeId.uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }

        UserDefaults.standard.set(
            ["title": "Episode One", "podcastTitle": "Podcast"],
            forKey: key
        )
        let viewModel = WatchViewModel()

        #expect(viewModel.syncTitle(for: episodeId, isEpisode: true) == "Podcast – Episode One")
    }

    @Test @MainActor
    func testPlaylists_PersistAndRestoreFromUserDefaults() {
        let playlistId = UUID()
        let episodeId = UUID()
        let raw: [[String: Any]] = [[
            "id": playlistId.uuidString,
            "title": "Watch Queue",
            "syncToWatch": true,
            "items": [[
                "episodeId": episodeId.uuidString,
                "kind": "episode",
                "sortOrder": 0,
                "title": "Episode One",
                "podcastTitle": "Show"
            ]]
        ]]

        let viewModel = WatchViewModel()
        defer {
            UserDefaults.standard.removeObject(forKey: viewModel.storedPlaylistsKey)
            UserDefaults.standard.removeObject(forKey: viewModel.storedPlaylistsUpdatedAtKey)
        }
        UserDefaults.standard.removeObject(forKey: viewModel.storedPlaylistsKey)
        UserDefaults.standard.removeObject(forKey: viewModel.storedPlaylistsUpdatedAtKey)

        viewModel.storePlaylists(raw)

        let restored = WatchViewModel()
        #expect(restored.playlists.count == 1)
        #expect(restored.playlists.first?.id == playlistId)
        #expect(restored.playlists.first?.items.first?.episodeId == episodeId)
    }

    @Test @MainActor
    func testSegmentReceiptMetadata_UsesAudiobookTitleForLocalListing() {
        let audiobookId = UUID()
        let key = "local_meta_\(audiobookId.uuidString)"
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            try? FileManager.default.removeItem(at: snapshotURL(for: audiobookId))
        }

        let viewModel = WatchViewModel()

        viewModel.updateLocalAudiobookMetadata(
            audiobookId: audiobookId,
            fileMetadata: [
                "title": "Opening Chapter",
                "segmentTitle": "Opening Chapter",
                "audiobookTitle": "Parent Audiobook",
                "author": "Author",
                "duration": 3600.0
            ],
            isSegment: true
        )
        viewModel.updateLocalAudiobookMetadata(
            audiobookId: audiobookId,
            fileMetadata: [
                "title": "Second Chapter",
                "segmentTitle": "Second Chapter",
                "audiobookTitle": "Parent Audiobook",
                "author": "Author",
                "duration": 3600.0
            ],
            isSegment: true
        )

        let meta = UserDefaults.standard.dictionary(forKey: key)
        let duration: Double? = {
            if let value = meta?["duration"] as? Double { return value }
            if let value = meta?["duration"] as? NSNumber { return value.doubleValue }
            return nil
        }()
        #expect(meta?["title"] as? String == "Parent Audiobook")
        #expect(meta?["author"] as? String == "Author")
        #expect(duration == 3600.0)
    }

    @Test @MainActor
    func testLegacySegmentReceiptMetadata_DoesNotOverwriteExistingAudiobookTitle() {
        let audiobookId = UUID()
        let key = "local_meta_\(audiobookId.uuidString)"
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            try? FileManager.default.removeItem(at: snapshotURL(for: audiobookId))
        }

        UserDefaults.standard.set(
            ["title": "Existing Audiobook", "author": "Author", "duration": 2400.0],
            forKey: key
        )

        let viewModel = WatchViewModel()
        viewModel.updateLocalAudiobookMetadata(
            audiobookId: audiobookId,
            fileMetadata: ["title": "Segment 7"],
            isSegment: true
        )

        let meta = UserDefaults.standard.dictionary(forKey: key)
        #expect(meta?["title"] as? String == "Existing Audiobook")
    }

    @Test
    func testMalformedPayloads_FallBackToSafeDefaults() {
        let book = WatchAudiobook(from: ["id": "not-a-uuid", "title": "Bad Book"])
        let segment = WatchAudioSegment(from: ["id": "not-a-uuid", "segmentIndex": 0])
        let episode = WatchEpisode(from: ["id": "not-a-uuid", "podcastId": "also-bad"])
        let onDeck = WatchOnDeckItem(from: ["id": "not-a-uuid", "title": "Broken"])

        #expect(book.title == "Bad Book")
        #expect(segment.segmentIndex == 0)
        #expect(episode.title == "Episode")
        #expect(onDeck.title == "Broken")
    }

    @Test @MainActor
    func testTransferProgress_UsesAggregateBookProgressWhenPresent() {
        let bookId = UUID()
        let viewModel = WatchViewModel()

        viewModel.handleTransferProgress([
            "audiobookId": bookId.uuidString,
            "segmentId": UUID().uuidString,
            "progress": 0.01,
            "bookProgress": 0.94
        ])

        #expect(viewModel.transferProgressByBook[bookId] == 0.94)
    }

    // MARK: - Segment manifest generations

    private func makeSegment(index: Int, id: UUID = UUID(), fileSize: Int64 = 1000) -> WatchAudioSegment {
        WatchAudioSegment(from: [
            "id": id.uuidString,
            "segmentIndex": index,
            "title": "Segment \(index + 1)",
            "startTime": Double(index) * 100.0,
            "duration": 100.0,
            "fileSize": fileSize,
            "isChapterBased": true
        ])
    }

    /// The Addie LaRue case: the phone re-split a 111-segment book into 81 segments. Merging
    /// by index left the old generation's segments at indices 81–110, producing a manifest
    /// belonging to no real split — which made all 111 files on disk fail identity checks and
    /// reported a fully-synced book as 0% playable.
    @Test
    func testMergeSegments_ResplitReplacesStoredManifestEntirely() {
        let id = UUID()
        defer { try? FileManager.default.removeItem(at: snapshotURL(for: id)) }

        let oldGeneration = (0..<111).map { makeSegment(index: $0) }
        WatchPersistenceManager.shared.saveSnapshot(
            WatchAudiobook(id: id, title: "Book", author: "Author", duration: 61822, segments: oldGeneration)
        )

        let newGeneration = (0..<81).map { makeSegment(index: $0) }
        WatchPersistenceManager.shared.mergeSegments(newGeneration, for: id)

        let stored = WatchPersistenceManager.shared.loadSnapshot(id: id)?.segments ?? []
        #expect(stored.count == 81)
        #expect(stored.map(\.id) == newGeneration.map(\.id))
        // No survivors from the dead generation at the tail indices.
        #expect(stored.allSatisfy { $0.segmentIndex < 81 })
        let oldIDs = Set(oldGeneration.map(\.id))
        #expect(stored.allSatisfy { !oldIDs.contains($0.id) })
    }

    /// A partial manifest within one generation must still fill gaps rather than truncating —
    /// this is the behaviour `mergeSegments` was originally written for.
    @Test
    func testMergeSegments_SameGenerationStillFillsGapsByIndex() {
        let id = UUID()
        defer { try? FileManager.default.removeItem(at: snapshotURL(for: id)) }

        let existing = (0..<5).map { makeSegment(index: $0) }
        WatchPersistenceManager.shared.saveSnapshot(
            WatchAudiobook(id: id, title: "Book", author: "Author", duration: 500, segments: existing)
        )

        // Same ids for the indices it covers → same generation, just a partial resend.
        let partial = [existing[1], existing[3]]
        WatchPersistenceManager.shared.mergeSegments(partial, for: id)

        let stored = WatchPersistenceManager.shared.loadSnapshot(id: id)?.segments ?? []
        #expect(stored.count == 5)
        #expect(stored.map(\.id) == existing.map(\.id))
    }

    @Test
    func testSegmentsShareGeneration_DetectsIdDivergenceAtSharedIndex() {
        let shared = makeSegment(index: 0)
        let other = makeSegment(index: 0)

        #expect(WatchPersistenceManager.segmentsShareGeneration(incoming: [shared], existing: [shared]))
        #expect(!WatchPersistenceManager.segmentsShareGeneration(incoming: [other], existing: [shared]))
        // No overlap to disagree on, and an empty side, are both "same generation".
        #expect(WatchPersistenceManager.segmentsShareGeneration(
            incoming: [makeSegment(index: 9)], existing: [shared]
        ))
        #expect(WatchPersistenceManager.segmentsShareGeneration(incoming: [shared], existing: []))
    }

    /// A re-split overwrites the segment file in place. Identity must be replaced wholesale,
    /// or the previous generation's checksum survives next to the new segmentId and the
    /// freshly-arrived correct file fails validation against the new manifest.
    @Test
    func testRecordFileIdentity_ReplacesRatherThanMergesStaleChecksum() throws {
        let id = UUID()
        let storage = WatchStorageManager.shared
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let filename = storage.segmentFilename(audiobookId: id, segmentIndex: 0)
        let url = docs.appendingPathComponent(filename)
        defer { try? FileManager.default.removeItem(at: url) }

        let payload = Data(repeating: 0xCD, count: 512)
        try payload.write(to: url)
        storage.notifyFileReceived(at: url, size: Int64(payload.count))

        storage.recordFileIdentity(filename: filename, segmentId: "OLD-ID", checksum: "old-checksum")
        // Re-split: new segment id, checksum verification disabled so none is supplied.
        storage.recordFileIdentity(filename: filename, segmentId: "NEW-ID", checksum: nil)

        let info = storage.segmentFileInfo(audiobookId: id, segmentIndex: 0)
        #expect(info?.segmentId == "NEW-ID")
        #expect(info?.checksum == nil)
    }

    /// Files that disagree with the manifest are retained, never deleted — a mismatch does not
    /// establish which side is wrong, and the manifest is the likelier culprit. Reconciling a
    /// whole book's worth of mismatches must leave every file on disk.
    @Test
    func testReconcileSegmentFiles_RetainsMismatchedFiles() async throws {
        let id = UUID()
        let storage = WatchStorageManager.shared
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let filename = storage.segmentFilename(audiobookId: id, segmentIndex: 0)
        let url = docs.appendingPathComponent(filename)
        defer { try? FileManager.default.removeItem(at: url) }

        let payload = Data(repeating: 0xAB, count: 1000)
        try payload.write(to: url)
        storage.notifyFileReceived(at: url, size: Int64(payload.count))
        storage.recordFileIdentity(filename: filename, segmentId: UUID().uuidString, checksum: nil)

        // Manifest expects a different segment id at index 0 → affirmative mismatch, which
        // under the old purge behaviour would have deleted this file.
        let expected = [makeSegment(index: 0, fileSize: Int64(payload.count))]
        #expect(WatchAudioManager.segmentIdentityCheck(
            expected: expected[0],
            actualSegmentId: storage.segmentFileInfo(audiobookId: id, segmentIndex: 0)?.segmentId,
            actualChecksum: nil,
            actualFileSize: Int64(payload.count)
        ).isUsable == false)

        storage.reconcileSegmentFiles(for: id, expectedSegments: expected)

        // Reconciling is bookkeeping only: the audio survives regardless of the verdict.
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    /// A fresh manifest must replace stale segments on the current audiobook, even though it
    /// already has segments. Gating this on `!hasSegments` is what blocked recovery.
    @Test @MainActor
    func testHandleSegmentManifest_ReplacesStaleSegmentsOnCurrentAudiobook() async {
        let id = UUID()
        defer { try? FileManager.default.removeItem(at: snapshotURL(for: id)) }

        let viewModel = WatchViewModel()
        let stale = (0..<3).map { makeSegment(index: $0) }
        viewModel.currentAudiobook = WatchAudiobook(
            id: id, title: "Book", author: "Author", duration: 300, segments: stale
        )

        let fresh = (0..<3).map { makeSegment(index: $0) }
        viewModel.handleSegmentManifest([
            "audiobookId": id.uuidString,
            "segments": fresh.map { segment in
                [
                    "id": segment.id.uuidString,
                    "index": segment.segmentIndex,
                    "title": segment.title as Any,
                    "startTime": segment.startTime,
                    "duration": segment.duration,
                    "fileSize": segment.fileSize,
                    "isChapterBased": segment.isChapterBased
                ] as [String: Any]
            },
            "totalSegments": fresh.count
        ])

        #expect(viewModel.currentAudiobook?.segments.map(\.id) == fresh.map(\.id))
        #expect(viewModel.segmentManifests[id]?.map(\.id) == fresh.map(\.id))
    }

    // MARK: - Segment identity absence

    /// A payload with no `id` must not receive a fabricated one. Identity is what playback
    /// validates on-disk files against, so a random UUID means "guaranteed mismatch" and
    /// makes every correct file unplayable — the bug that stranded a fully-synced book.
    @Test
    func testSegmentWithoutID_UsesSentinelRatherThanRandomUUID() {
        let a = WatchAudioSegment(from: ["segmentIndex": 0, "fileSize": Int64(1000)])
        let b = WatchAudioSegment(from: ["segmentIndex": 0, "fileSize": Int64(1000)])

        #expect(!a.hasKnownID)
        #expect(a.id == WatchAudioSegment.unknownID)
        // Two parses of the same id-less payload must agree; random UUIDs would not.
        #expect(a.id == b.id)

        let real = WatchAudioSegment(from: ["id": UUID().uuidString, "segmentIndex": 0])
        #expect(real.hasKnownID)
    }

    /// A segment with no known id must fall back to size-only validation, not be rejected.
    @Test
    func testSegmentIdentityCheck_GrandfathersSegmentWithoutKnownID() {
        let segment = WatchAudioSegment(from: ["segmentIndex": 0, "fileSize": Int64(1000)])

        let check = WatchAudioManager.segmentIdentityCheck(
            expected: segment,
            actualSegmentId: UUID().uuidString,
            actualChecksum: nil,
            actualFileSize: 1000
        )

        #expect(check.isUsable)
        #expect(check == .grandfatheredNoIdentity)
    }

    /// Unknown ids carry no generation information, so they must not look like a re-split and
    /// trigger a wholesale manifest replacement.
    @Test
    func testSegmentsShareGeneration_IgnoresUnknownIDs() {
        let known = makeSegment(index: 0)
        let unknown = WatchAudioSegment(from: ["segmentIndex": 0, "fileSize": Int64(1000)])

        #expect(WatchPersistenceManager.segmentsShareGeneration(incoming: [unknown], existing: [known]))
        #expect(WatchPersistenceManager.segmentsShareGeneration(incoming: [known], existing: [unknown]))
    }

    /// The sentinel must survive a snapshot round-trip as "unknown" rather than hardening into
    /// a real-looking id that would then fail validation.
    @Test
    func testUnknownSegmentID_SurvivesSnapshotRoundTrip() {
        let id = UUID()
        defer { try? FileManager.default.removeItem(at: snapshotURL(for: id)) }

        let segment = WatchAudioSegment(from: ["segmentIndex": 0, "fileSize": Int64(1000)])
        WatchPersistenceManager.shared.saveSnapshot(
            WatchAudiobook(id: id, title: "Book", author: "Author", duration: 100, segments: [segment])
        )

        let restored = WatchPersistenceManager.shared.loadSnapshot(id: id)?.segments.first
        #expect(restored?.hasKnownID == false)
    }

    private func waitForAudiobookUpdate() async {
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    private func waitForSnapshot(
        id: UUID,
        timeout: TimeInterval = 3,
        until isReady: (WatchAudiobook) -> Bool
    ) async -> WatchAudiobook? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let snapshot = WatchPersistenceManager.shared.loadSnapshot(id: id), isReady(snapshot) { return snapshot }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return WatchPersistenceManager.shared.loadSnapshot(id: id)
    }
}

/// P4: the phone can only run its newer-wins check if the Watch says when the book finished.
struct WatchCompletionMessageTests {
    @Test
    func testAudiobookCompletedMessage_CarriesFinishTime() {
        let id = UUID()
        let finishedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let message = WatchAudioManager.audiobookCompletedMessage(audiobookId: id, finishedAt: finishedAt)

        #expect(message["action"] as? String == "markCompleted")
        #expect(message["audiobookId"] as? String == id.uuidString)
        #expect(message["timestamp"] as? Double == finishedAt.timeIntervalSince1970)
    }
}
