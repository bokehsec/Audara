import XCTest
import CoreData
@testable import Audara

@MainActor
final class WatchConnectivityManagerTests: XCTestCase {

    func testStaleTransportCommandAge_DropsCommandsOlderThanLimit() {
        let now = Date()
        let late: [String: Any] = ["action": "play", "timestamp": now.timeIntervalSince1970 - 60]
        let fresh: [String: Any] = ["action": "play", "timestamp": now.timeIntervalSince1970 - 2]
        let legacy: [String: Any] = ["action": "skipForward"]

        XCTAssertNotNil(WatchConnectivityManager.staleTransportCommandAge(late, now: now))
        XCTAssertNil(WatchConnectivityManager.staleTransportCommandAge(fresh, now: now))
        XCTAssertNil(WatchConnectivityManager.staleTransportCommandAge(legacy, now: now), "Commands from older Watch builds carry no timestamp and are still accepted")
    }

    func testPlaybackUpdatesAvailable_WhenWatchAppMissing_ReturnsFalse() {
        let result = WatchConnectivityManager.playbackUpdatesAvailable(
            featureEnabled: true,
            isSessionSupported: true,
            hasSession: true,
            isWatchAppInstalled: false
        )

        XCTAssertFalse(result)
    }

    func testPlaybackUpdatesAvailable_WhenFeatureDisabled_ReturnsFalse() {
        let result = WatchConnectivityManager.playbackUpdatesAvailable(
            featureEnabled: false,
            isSessionSupported: true,
            hasSession: true,
            isWatchAppInstalled: true
        )

        XCTAssertFalse(result)
    }

    func testBookmarkChangeExtraction_ReturnsAudiobookIDsForBookmarkMutations() {
        let persistenceController = PersistenceController(inMemory: true)
        let context = persistenceController.viewContext
        let audiobookID = UUID()
        let audiobook = Audiobook(context: context)
        audiobook.id = audiobookID
        audiobook.title = "Book"

        let bookmark = insertBookmark(in: context, audiobook: audiobook)

        XCTAssertEqual(
            WatchConnectivityManager.audiobookIDsAffectedByBookmarkChanges(
                inserted: [bookmark],
                updated: [],
                deleted: []
            ),
            [audiobookID]
        )
        XCTAssertEqual(
            WatchConnectivityManager.audiobookIDsAffectedByBookmarkChanges(
                inserted: [],
                updated: [bookmark],
                deleted: []
            ),
            [audiobookID]
        )
        XCTAssertEqual(
            WatchConnectivityManager.audiobookIDsAffectedByBookmarkChanges(
                inserted: [],
                updated: [],
                deleted: [bookmark]
            ),
            [audiobookID]
        )
    }

    func testBookmarkChangeExtraction_IgnoresEpisodeOnlyBookmarks() {
        let persistenceController = PersistenceController(inMemory: true)
        let context = persistenceController.viewContext
        let episodeBookmark = insertBookmark(in: context, audiobook: nil)

        let affectedIDs = WatchConnectivityManager.audiobookIDsAffectedByBookmarkChanges(
            inserted: [episodeBookmark],
            updated: [],
            deleted: []
        )

        XCTAssertTrue(affectedIDs.isEmpty)
    }

    func testAudiobookUserInfoStub_PreservesExplicitEmptyBookmarks() {
        let stub = WatchConnectivityManager.audiobookUserInfoStub(
            from: [
                "id": UUID().uuidString,
                "title": "Book",
                "bookmarks": [] as [[String: Any]]
            ],
            includeTiming: false
        )

        XCTAssertNotNil(stub["bookmarks"])
        XCTAssertEqual((stub["bookmarks"] as? [[String: Any]])?.count, 0)
    }

    func testRequestedRestoreContext_WhenMessageContainsPlayableIdentity_UsesMessageValues() {
        let fallback = PlaybackRestoreContext(
            contentID: UUID(),
            contentType: .audiobook,
            position: 12,
            updatedAt: 100,
            title: "Fallback"
        )
        let requestedID = UUID()
        let message: [String: Any] = [
            "action": "play",
            "contentId": requestedID.uuidString,
            "contentType": "podcastEpisode",
            "currentTime": 45.5,
            "timestamp": 200.0,
            "contentTitle": "Episode Title"
        ]

        let context = PlaybackRestorationCoordinator.requestedContext(from: message, fallback: fallback)

        XCTAssertEqual(
            context,
            PlaybackRestoreContext(
                contentID: requestedID,
                contentType: .podcastEpisode,
                position: 45.5,
                updatedAt: 200.0,
                title: "Episode Title"
            )
        )
    }

    func testRequestedRestoreContext_WhenMessageMissingIdentity_FallsBackToStoredContext() {
        let fallback = PlaybackRestoreContext(
            contentID: UUID(),
            contentType: .audiobook,
            position: 321,
            updatedAt: 400,
            title: "Stored Book"
        )

        let context = PlaybackRestorationCoordinator.requestedContext(
            from: ["action": "play"],
            fallback: fallback
        )

        XCTAssertEqual(context, fallback)
    }

    // P1: a Watch tap on item B carries no position; the stored context describes item A.
    func testRequestedRestoreContext_WhenMessageHasNoPositionAndFallbackIsAnotherItem_IgnoresFallbackValues() {
        let fallback = PlaybackRestoreContext(
            contentID: UUID(),
            contentType: .audiobook,
            position: 5_000,
            updatedAt: 100,
            title: "Item A"
        )
        let requestedID = UUID()
        let message: [String: Any] = [
            "action": "play",
            "contentId": requestedID.uuidString,
            "contentType": "audiobook"
        ]

        let context = PlaybackRestorationCoordinator.requestedContext(from: message, fallback: fallback)

        XCTAssertEqual(context?.contentID, requestedID)
        XCTAssertEqual(context?.position, 0, "Item A's position must not be applied to item B")
        XCTAssertNil(context?.title, "Item A's title must not be applied to item B")
        XCTAssertNotEqual(context?.updatedAt, 100, "Item A's time must not be applied to item B")
    }

    func testRequestedRestoreContext_WhenMessageHasNoPositionAndFallbackIsSameItem_UsesFallbackValues() {
        let itemID = UUID()
        let fallback = PlaybackRestoreContext(
            contentID: itemID,
            contentType: .podcastEpisode,
            position: 75,
            updatedAt: 100,
            title: "Same Episode"
        )
        let message: [String: Any] = [
            "action": "play",
            "contentId": itemID.uuidString,
            "contentType": "podcastEpisode"
        ]

        let context = PlaybackRestorationCoordinator.requestedContext(from: message, fallback: fallback)

        XCTAssertEqual(context, fallback)
    }

    func testRequestedRestoreContext_WhenFallbackHasSameIDButOtherType_IgnoresFallbackValues() {
        let sharedID = UUID()
        let fallback = PlaybackRestoreContext(
            contentID: sharedID,
            contentType: .audiobook,
            position: 75,
            updatedAt: 100,
            title: "Book"
        )
        let message: [String: Any] = [
            "action": "play",
            "contentId": sharedID.uuidString,
            "contentType": "podcastEpisode"
        ]

        let context = PlaybackRestorationCoordinator.requestedContext(from: message, fallback: fallback)

        XCTAssertEqual(context?.position, 0)
        XCTAssertNil(context?.title)
    }

    func testRestoreStartPosition_WhenMessageHasNoPosition_UsesItemsSavedPosition() {
        let itemID = UUID()
        let message: [String: Any] = [
            "action": "play",
            "contentId": itemID.uuidString,
            "contentType": "audiobook"
        ]
        // Even a context that claims a later position must not beat the item's own saved one
        // when the Watch did not send a position.
        let context = PlaybackRestoreContext(
            contentID: itemID, contentType: .audiobook, position: 9_000, updatedAt: 100, title: nil
        )

        XCTAssertEqual(
            PlaybackRestorationCoordinator.restoreStartPosition(savedPosition: 120, message: message, context: context),
            120
        )
    }

    func testRestoreStartPosition_WhenMessageCarriesPosition_UsesFurthestPosition() {
        let itemID = UUID()
        let message: [String: Any] = [
            "action": "play",
            "contentId": itemID.uuidString,
            "contentType": "audiobook",
            "currentTime": 300.0
        ]
        let context = PlaybackRestorationCoordinator.requestedContext(from: message, fallback: nil)!

        XCTAssertEqual(
            PlaybackRestorationCoordinator.restoreStartPosition(savedPosition: 120, message: message, context: context),
            300
        )
        XCTAssertEqual(
            PlaybackRestorationCoordinator.restoreStartPosition(savedPosition: 400, message: message, context: context),
            400
        )
    }

    // P4: Watch "finished"/"played" reports use the same newer-wins rule as positions.
    func testWatchCompletion_WhenPhoneListenedAfterWatchFinished_IsRejected() {
        XCTAssertFalse(WatchConnectivityManager.shouldApplyWatchCompletion(
            finishedAt: 1_000,
            lastWatchReportAt: 900,
            localPosition: 0,
            localTimestamp: 2_000,
            localIsActivelyPlaying: false,
            now: 3_000
        ))
    }

    func testWatchCompletion_WhenFinishIsNewerThanPhoneActivity_IsAccepted() {
        XCTAssertTrue(WatchConnectivityManager.shouldApplyWatchCompletion(
            finishedAt: 2_500,
            lastWatchReportAt: 2_400,
            localPosition: 3_590,
            localTimestamp: 2_400,
            localIsActivelyPlaying: false,
            now: 3_000
        ))
    }

    func testWatchCompletion_WhenFinishTiesWatchsOwnLastPositionAtTheEnd_IsAccepted() {
        // The Watch's final position report (at the very end) can land just before the finish.
        XCTAssertTrue(WatchConnectivityManager.shouldApplyWatchCompletion(
            finishedAt: 2_400.1,
            lastWatchReportAt: 2_400,
            localPosition: 3_600,
            localTimestamp: 2_400,
            localIsActivelyPlaying: false,
            now: 3_000
        ))
    }

    func testWatchCompletion_LegacyMessageWithoutTime_RejectedWhenPhoneListenedAfterWatchsLastReport() {
        XCTAssertFalse(WatchConnectivityManager.shouldApplyWatchCompletion(
            finishedAt: nil,
            lastWatchReportAt: 1_000,
            localPosition: 30,
            localTimestamp: 2_000,
            localIsActivelyPlaying: false,
            now: 3_000
        ))
    }

    func testWatchCompletion_LegacyMessageWithoutTime_AcceptedWhenWatchWasLastToReport() {
        XCTAssertTrue(WatchConnectivityManager.shouldApplyWatchCompletion(
            finishedAt: nil,
            lastWatchReportAt: 2_000,
            localPosition: 3_500,
            localTimestamp: 2_000,
            localIsActivelyPlaying: false,
            now: 3_000
        ))
    }

    func testWatchCompletion_LegacyMessageWithoutTimeOrWatchHistory_KeepsOldBehaviour() {
        XCTAssertTrue(WatchConnectivityManager.shouldApplyWatchCompletion(
            finishedAt: nil,
            lastWatchReportAt: nil,
            localPosition: 30,
            localTimestamp: 2_000,
            localIsActivelyPlaying: false,
            now: 3_000
        ))
    }

    @MainActor
    func testPlaybackRestorationCoordinator_RoundTripsStoredContext() {
        let suiteName = "WatchConnectivityManagerTests.\(#function)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let coordinator = PlaybackRestorationCoordinator(defaults: defaults)
        let context = PlaybackRestoreContext(
            contentID: UUID(),
            contentType: .audiobook,
            position: 98.7,
            updatedAt: 1234.5,
            title: "Stored Title"
        )

        coordinator.persist(context: context)

        XCTAssertEqual(coordinator.storedContext(), context)

        defaults.removePersistentDomain(forName: suiteName)
    }

    private func insertBookmark(in context: NSManagedObjectContext, audiobook: Audiobook?) -> NSManagedObject {
        let entity = NSEntityDescription.entity(forEntityName: "Bookmark", in: context)!
        let bookmark = NSManagedObject(entity: entity, insertInto: context)
        bookmark.setValue(UUID(), forKey: "id")
        bookmark.setValue("Bookmark", forKey: "title")
        bookmark.setValue(12.0, forKey: "position")
        bookmark.setValue(Date(), forKey: "createdDate")
        if let audiobook {
            bookmark.setValue(audiobook, forKey: "audiobook")
        }
        return bookmark
    }
}
