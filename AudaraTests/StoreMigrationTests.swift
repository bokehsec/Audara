import XCTest
import CoreData
@testable import Audara

/// Migration harness (persistence audit F2.2): every prior model version must open
/// under the current model via lightweight migration. A failure here means shipping
/// would hand existing installs a migration error at startup — which, before F2.1,
/// meant a silent library reset. This suite is the gate for any new model version.
final class StoreMigrationTests: XCTestCase {

    private var scratchDirectory: URL!

    override func setUpWithError() throws {
        scratchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoreMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let scratchDirectory {
            try? FileManager.default.removeItem(at: scratchDirectory)
        }
    }

    // MARK: - Model discovery

    private func momdURL() throws -> URL {
        let bundle = Bundle(for: PersistenceController.self)
        return try XCTUnwrap(
            bundle.url(forResource: "DataModel", withExtension: "momd"),
            "DataModel.momd not found in app bundle"
        )
    }

    private func currentModel() throws -> NSManagedObjectModel {
        try XCTUnwrap(NSManagedObjectModel(contentsOf: momdURL()), "current model failed to load")
    }

    /// All individual model versions compiled into the momd, keyed by version name.
    private func allModelVersions() throws -> [(name: String, model: NSManagedObjectModel)] {
        let contents = try FileManager.default.contentsOfDirectory(
            at: momdURL(), includingPropertiesForKeys: nil
        )
        return try contents
            .filter { $0.pathExtension == "mom" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                let model = try XCTUnwrap(
                    NSManagedObjectModel(contentsOf: url),
                    "failed to load model version \(url.lastPathComponent)"
                )
                return (url.deletingPathExtension().lastPathComponent, model)
            }
    }

    // MARK: - Tests

    func testEveryPriorModelVersionMigratesToCurrent() throws {
        let current = try currentModel()
        let versions = try allModelVersions()
        XCTAssertGreaterThan(versions.count, 1, "expected multiple compiled model versions")

        var testedCount = 0
        for (name, oldModel) in versions {
            // Skip the version that IS the current model.
            if oldModel.entityVersionHashesByName == current.entityVersionHashesByName { continue }
            try assertMigrates(from: oldModel, versionName: name, to: current)
            testedCount += 1
        }
        XCTAssertGreaterThan(testedCount, 0, "no prior versions were exercised")
    }

    /// PinePodsVersion adds device-local link entities. A store from the previous version must keep
    /// its podcasts and episodes, and the new entities must start empty and accept rows.
    func testPinePodsVersionAddsLinkEntitiesAndKeepsPodcastData() throws {
        let current = try currentModel()
        for name in ["PinePodsPodcastLink", "PinePodsEpisodeLink"] {
            XCTAssertNotNil(current.entitiesByName[name], "\(name) missing from the current model")
        }
        let inverse = current.entitiesByName["Episode"]?.relationshipsByName["pinepodsLink"]?.inverseRelationship
        XCTAssertEqual(inverse?.entity.name, "PinePodsEpisodeLink")
        XCTAssertEqual(current.entitiesByName["Podcast"]?.relationshipsByName["pinepodsLink"]?.inverseRelationship?.name, "podcast")
        XCTAssertTrue(current.entitiesByName["PinePodsEpisodeLink"]?.uniquenessConstraints.isEmpty == true)

        let previous = try XCTUnwrap(allModelVersions().first { $0.name == "PlaybackSpeedVersion" }, "PlaybackSpeedVersion not found").model
        XCTAssertNil(previous.entitiesByName["PinePodsEpisodeLink"])

        let storeURL = scratchDirectory.appendingPathComponent("PinePodsPrior.sqlite")
        do {
            let coordinator = NSPersistentStoreCoordinator(managedObjectModel: previous)
            let store = try coordinator.addPersistentStore(type: .sqlite, at: storeURL, options: nil)
            let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            context.persistentStoreCoordinator = coordinator
            try context.performAndWait {
                let podcast = NSManagedObject(entity: previous.entitiesByName["Podcast"]!, insertInto: context)
                podcast.setValue(UUID(), forKey: "id")
                podcast.setValue("https://feeds.example.com/show", forKey: "feedURL")
                podcast.setValue("Show", forKey: "title")
                podcast.setValue(Date(), forKey: "subscribed")
                let episode = NSManagedObject(entity: previous.entitiesByName["Episode"]!, insertInto: context)
                episode.setValue(UUID(), forKey: "id")
                episode.setValue("g", forKey: "guid")
                episode.setValue("Ep", forKey: "title")
                episode.setValue(Date(), forKey: "pubDate")
                episode.setValue("https://cdn.example.com/1.mp3", forKey: "enclosureURL")
                episode.setValue(Date(), forKey: "dateAdded")
                episode.setValue(321.0, forKey: "currentTime")
                episode.setValue(podcast, forKey: "podcast")
                try context.save()
            }
            try coordinator.remove(store)
        }

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: current)
        _ = try coordinator.addPersistentStore(type: .sqlite, at: storeURL, options: [
            NSMigratePersistentStoresAutomaticallyOption: true,
            NSInferMappingModelAutomaticallyOption: true
        ])
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let episodes = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Episode"))
            XCTAssertEqual(episodes.count, 1)
            XCTAssertEqual(episodes.first?.value(forKey: "currentTime") as? Double, 321.0)
            XCTAssertNil(episodes.first?.value(forKey: "pinepodsLink"))
            XCTAssertEqual(try context.count(for: NSFetchRequest<NSManagedObject>(entityName: "PinePodsEpisodeLink")), 0)

            let link = NSManagedObject(entity: current.entitiesByName["PinePodsEpisodeLink"]!, insertInto: context)
            XCTAssertEqual(link.value(forKey: "needsPush") as? Bool, false)
            XCTAssertEqual(link.value(forKey: "hasSyncedBaseline") as? Bool, false)
            XCTAssertEqual(link.value(forKey: "pushAttempts") as? Int32, 0)
            link.setValue(episodes.first, forKey: "episode")
            try context.save()
            XCTAssertNotNil(episodes.first?.value(forKey: "pinepodsLink"))
        }
    }

    func testMigrationFailureClassification() {
        let migrationError = NSError(
            domain: NSCocoaErrorDomain, code: NSPersistentStoreIncompatibleVersionHashError
        )
        XCTAssertTrue(PersistenceController.isMigrationFailure(migrationError))

        let missingMapping = NSError(
            domain: NSCocoaErrorDomain, code: NSMigrationMissingMappingModelError
        )
        XCTAssertTrue(PersistenceController.isMigrationFailure(missingMapping))

        let corruptFile = NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError)
        XCTAssertFalse(PersistenceController.isMigrationFailure(corruptFile))

        let sqliteDomain = NSError(domain: NSSQLiteErrorDomain, code: 11)
        XCTAssertFalse(PersistenceController.isMigrationFailure(sqliteDomain))
    }

    // MARK: - Harness

    private func assertMigrates(
        from oldModel: NSManagedObjectModel,
        versionName: String,
        to currentModel: NSManagedObjectModel
    ) throws {
        let storeURL = scratchDirectory
            .appendingPathComponent(versionName, isDirectory: true)
            .appendingPathComponent("DataModel.sqlite")
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )

        // 1. Create a store with the OLD model and seed a row.
        let seeded = try createAndSeedStore(at: storeURL, model: oldModel, versionName: versionName)

        // 2. Reopen with the CURRENT model, lightweight migration only — the exact
        //    configuration production uses (PersistenceController.configuredContainer).
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: currentModel)
        do {
            let store = try coordinator.addPersistentStore(
                type: .sqlite,
                at: storeURL,
                options: [
                    NSMigratePersistentStoresAutomaticallyOption: true,
                    NSInferMappingModelAutomaticallyOption: true
                ]
            )
            // 3. Seeded data must survive the migration.
            if seeded {
                let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
                context.persistentStoreCoordinator = coordinator
                try context.performAndWait {
                    let request = NSFetchRequest<NSManagedObject>(entityName: "Audiobook")
                    let books = try context.fetch(request)
                    XCTAssertEqual(books.count, 1, "[\(versionName)] seeded audiobook lost in migration")
                    XCTAssertEqual(
                        books.first?.value(forKey: "title") as? String,
                        "Migration Fixture",
                        "[\(versionName)] seeded title corrupted in migration"
                    )
                }
            }
            try coordinator.remove(store)
        } catch {
            XCTFail("[\(versionName)] lightweight migration to current model FAILED: \(error). A new model version has broken the migration chain — an explicit mapping model (or staged migration) is required before shipping.")
        }
    }

    /// Creates a store with `model` and inserts one Audiobook, filling any required
    /// attributes generically. Returns false (empty-store migration only) if this
    /// model version can't be seeded generically — still a valid schema-migration check.
    private func createAndSeedStore(at storeURL: URL, model: NSManagedObjectModel, versionName: String) throws -> Bool {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(type: .sqlite, at: storeURL, options: nil)
        defer { try? coordinator.remove(store) }

        guard let entity = model.entitiesByName["Audiobook"] else { return false }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator

        var seeded = false
        context.performAndWait {
            let book = NSManagedObject(entity: entity, insertInto: context)
            for (name, attribute) in entity.attributesByName
            where !attribute.isOptional && attribute.defaultValue == nil {
                book.setValue(Self.dummyValue(for: attribute.attributeType), forKey: name)
            }
            if entity.attributesByName["id"] != nil { book.setValue(UUID(), forKey: "id") }
            if entity.attributesByName["title"] != nil { book.setValue("Migration Fixture", forKey: "title") }
            do {
                try context.save()
                seeded = true
            } catch {
                // Version not generically seedable (e.g. required relationship) —
                // fall back to schema-only migration coverage for this version.
                context.reset()
                print("[\(versionName)] seed skipped: \(error.localizedDescription)")
            }
        }
        return seeded
    }

    private static func dummyValue(for type: NSAttributeType) -> Any? {
        switch type {
        case .stringAttributeType: return "x"
        case .integer16AttributeType, .integer32AttributeType, .integer64AttributeType: return 0
        case .doubleAttributeType, .floatAttributeType: return 0.0
        case .booleanAttributeType: return false
        case .dateAttributeType: return Date()
        case .UUIDAttributeType: return UUID()
        case .URIAttributeType: return URL(string: "file:///fixture")
        case .binaryDataAttributeType: return Data()
        case .decimalAttributeType: return NSDecimalNumber.zero
        default: return nil
        }
    }
}
