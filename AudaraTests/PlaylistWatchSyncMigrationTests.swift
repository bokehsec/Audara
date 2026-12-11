import XCTest
import CoreData
@testable import Audara

@MainActor
final class PlaylistWatchSyncMigrationTests: XCTestCase {

    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
    }

    override func tearDown() {
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    // Verify the current model version includes syncToWatch on Playlist with default NO.
    func testPlaylistSyncToWatchAttributeExistsWithDefaultNo() throws {
        let model = context.persistentStoreCoordinator!.managedObjectModel
        let entity = try XCTUnwrap(model.entitiesByName["Playlist"], "Playlist entity missing from model")
        let attr = try XCTUnwrap(entity.attributesByName["syncToWatch"], "syncToWatch attribute missing from Playlist entity")

        XCTAssertEqual(attr.attributeType, .booleanAttributeType)
        XCTAssertEqual(attr.defaultValue as? Bool, false)
    }

    func testSmartPlaylistAttributesExistWithManualDefault() throws {
        let model = context.persistentStoreCoordinator!.managedObjectModel
        let entity = try XCTUnwrap(model.entitiesByName["Playlist"], "Playlist entity missing from model")
        let kind = try XCTUnwrap(entity.attributesByName["kind"], "kind attribute missing from Playlist entity")
        let rules = try XCTUnwrap(entity.attributesByName["smartRulesJSON"], "smartRulesJSON attribute missing from Playlist entity")
        let systemKey = try XCTUnwrap(entity.attributesByName["systemKey"], "systemKey attribute missing from Playlist entity")

        XCTAssertEqual(kind.attributeType, .stringAttributeType)
        XCTAssertEqual(kind.defaultValue as? String, "manual")
        XCTAssertFalse(kind.isOptional)
        XCTAssertEqual(rules.attributeType, .stringAttributeType)
        XCTAssertTrue(rules.isOptional)
        XCTAssertEqual(systemKey.attributeType, .stringAttributeType)
        XCTAssertTrue(systemKey.isOptional)
    }

    func testPodcastFavoriteAttributeExistsWithDefaultFalse() throws {
        let model = context.persistentStoreCoordinator!.managedObjectModel
        let entity = try XCTUnwrap(model.entitiesByName["Podcast"], "Podcast entity missing from model")
        let attr = try XCTUnwrap(entity.attributesByName["isFavorite"], "isFavorite attribute missing from Podcast entity")

        XCTAssertEqual(attr.attributeType, .booleanAttributeType)
        XCTAssertEqual(attr.defaultValue as? Bool, false)
    }

    // Verify that newly created Playlist instances default syncToWatch to false.
    func testNewPlaylistDefaultsSyncToWatchFalse() throws {
        let playlist = Playlist(context: context)
        playlist.id = UUID()
        playlist.title = "Test"
        playlist.createdAt = Date()
        playlist.updatedAt = Date()
        try context.save()

        XCTAssertFalse(playlist.syncToWatch)
        XCTAssertEqual(playlist.kind, "manual")
    }

    // Verify that syncToWatch persists correctly across a save/fetch cycle.
    func testSyncToWatchRoundTrips() throws {
        let id = UUID()
        let playlist = Playlist(context: context)
        playlist.id = id
        playlist.title = "Synced"
        playlist.createdAt = Date()
        playlist.updatedAt = Date()
        playlist.syncToWatch = true
        try context.save()

        context.reset()

        let request = NSFetchRequest<Playlist>(entityName: "Playlist")
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        let fetched = try context.fetch(request)
        let refetched = try XCTUnwrap(fetched.first)
        XCTAssertTrue(refetched.syncToWatch)
    }
}
