import Foundation
import CoreData
import os
// TODO: Re-enable CloudKit when Apple Developer account is configured
// import CloudKit

enum PersistentStoreStartupState: Equatable {
    case ready
    case recovered(recoveryDirectory: URL, message: String)
    case unrecoverable(message: String)

    var recoveryMessage: String? {
        switch self {
        case .ready, .unrecoverable:
            return nil
        case .recovered(_, let message):
            return message
        }
    }

    var failureMessage: String? {
        switch self {
        case .unrecoverable(let message):
            return message
        case .ready, .recovered:
            return nil
        }
    }
}

class PersistenceController: ObservableObject {
    static let shared = PersistenceController()

    static let preview: PersistenceController = {
        let controller = PersistenceController(inMemory: true)
        let viewContext = controller.container.viewContext

        // Add sample data for previews if needed
        // Example: create a sample audiobook
        // let audiobook = Audiobook(context: viewContext)
        // audiobook.id = UUID()
        // audiobook.title = "Sample Audiobook"

        do {
            try viewContext.save()
        } catch {
            fatalError("Preview Core Data failed: \(error)")
        }

        return controller
    }()

    @Published private(set) var startupState: PersistentStoreStartupState = .ready

    // TODO: Switch back to NSPersistentCloudKitContainer when CloudKit is ready
    lazy var container: NSPersistentContainer = {
        makeContainer()
    }()
    
    /// Retry loading the persistent store after a previous unrecoverable failure.
    /// Creates a fresh container and attempts load + recovery again.
    func retryStartup() {
        container = makeContainer()
    }

    private let inMemory: Bool
    private let storeURL: URL?
    private let fileManager: FileManager

    init(
        inMemory: Bool = false,
        storeURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.inMemory = inMemory
        self.storeURL = storeURL
        self.fileManager = fileManager
        _ = container
    }
    
    var viewContext: NSManagedObjectContext {
        return container.viewContext
    }

    func makeBackgroundContext(name: String? = nil) -> NSManagedObjectContext {
        let background = container.newBackgroundContext()
        background.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        background.automaticallyMergesChangesFromParent = true
        if let name {
            background.name = name
        }
        return background
    }

    func performBackgroundTask<T>(
        name: String? = nil,
        _ block: @escaping (NSManagedObjectContext) throws -> T
    ) async throws -> T {
        let context = makeBackgroundContext(name: name)
        return try await context.perform {
            try block(context)
        }
    }
    
    private static let logger = Logger(subsystem: "com.audara.app", category: "persistence")

    func save() {
        let context = container.viewContext

        if context.hasChanges {
            do {
                try context.save()
            } catch {
                Self.logger.error("viewContext save failed: \(error.localizedDescription)")
            }
        }
    }
    
    /// Persistent history tracking is enabled for remote-change notifications, but nothing
    /// consumes or tokens old entries, so the store grows without bound if never purged (F4).
    func purgePersistentHistory(olderThan interval: TimeInterval = 7 * 24 * 3600) async {
        guard !inMemory else { return }
        let cutoff = Date().addingTimeInterval(-interval)
        do {
            try await performBackgroundTask(name: "historyPurge") { context in
                let request = NSPersistentHistoryChangeRequest.deleteHistory(before: cutoff)
                try context.execute(request)
            }
        } catch {
            Self.logger.error("Persistent history purge failed: \(error.localizedDescription)")
        }
    }

    func deleteAudiobook(_ audiobook: Audiobook) {
        container.viewContext.delete(audiobook)
        save()
    }
    
    func createAudiobook(title: String, author: String?, narrator: String?, fileURL: URL) -> Audiobook {
        let audiobook = Audiobook(context: container.viewContext)
        audiobook.id = UUID()
        audiobook.title = title
        audiobook.author = author
        audiobook.fileURL = fileURL
        audiobook.dateAdded = Date()
        audiobook.lastPlayedDate = nil
        audiobook.currentTime = 0.0
        audiobook.duration = 0.0
        audiobook.isCompleted = false
        
        save()
        return audiobook
    }
    
    // TODO: Implement bookmark and chapter management methods
    // Currently disabled due to Core Data generation issues
    // The Bookmark and Chapter entities exist in the model but extensions aren't being compiled properly

    /// Deletes all user data from Core Data and removes local sync artifacts.
    /// This includes audiobooks, segments, bookmarks, chapters, and all sync state entities.
    func deleteAllData() {
        let context = container.viewContext
        let psc = container.persistentStoreCoordinator

        // Order from child to parent to be safe when not using cascading deletes
        let entityNames = [
            "Download",
            "PlaylistItem",
            "Playlist",
            "SegmentSyncState",
            "WatchSyncState",
            "AudiobookSourcePart",
            "AudiobookSegment",
            "Bookmark",
            "Chapter",
            "Episode",
            "Podcast",
            "Audiobook"
        ]

        for name in entityNames {
            let fetch = NSFetchRequest<NSFetchRequestResult>(entityName: name)
            let delete = NSBatchDeleteRequest(fetchRequest: fetch)
            delete.resultType = .resultTypeObjectIDs
            do {
                if let result = try psc.execute(delete, with: context) as? NSBatchDeleteResult,
                   let objectIDs = result.result as? [NSManagedObjectID],
                   !objectIDs.isEmpty {
                    // Merge deletions into the context to keep it in sync
                    let changes: [AnyHashable: Any] = [NSDeletedObjectsKey: objectIDs]
                    NSManagedObjectContext.mergeChanges(fromRemoteContextSave: changes, into: [context])
                }
            } catch {
                #if DEBUG
                print("Failed to batch delete entity \(name): \(error)")
                #endif
            }
        }

        let fm = FileManager.default

        // Best effort cleanup of local file artifacts
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let cleanupDirs = [
            docs.appendingPathComponent("WatchSync"),
            docs.appendingPathComponent("Audiobooks"),
            docs.appendingPathComponent("Podcasts"),
            appSupport.appendingPathComponent("Segments"),
            // Current homes of imported audiobooks and podcast downloads
            appSupport.appendingPathComponent("Audiobooks"),
            appSupport.appendingPathComponent("Podcasts")
        ]
        for dir in cleanupDirs {
            guard fm.fileExists(atPath: dir.path) else { continue }
            do {
                try fm.removeItem(at: dir)
            } catch {
                #if DEBUG
                print("Failed to remove \(dir.lastPathComponent) directory: \(error)")
                #endif
            }
        }
    }

    private func makeContainer() -> NSPersistentContainer {
        if inMemory {
            let container = configuredContainer(inMemory: true, storeURL: nil)
            if let error = loadPersistentStoresSynchronously(for: container) {
                startupState = .unrecoverable(message: "Failed to initialize preview store: \(error.localizedDescription)")
            } else {
                startupState = .ready
                configureViewContext(container.viewContext)
            }
            return container
        }

        let initialContainer = configuredContainer(inMemory: false, storeURL: resolvedStoreURL())
        if let initialError = loadPersistentStoresSynchronously(for: initialContainer) {
            // Migration-class failures mean the data is intact and the model/mapping is
            // wrong — resetting the store here would destroy a perfectly good library.
            // Surface as unrecoverable (retry / app-update fixes it) instead of wiping (F2.1).
            if Self.isMigrationFailure(initialError) {
                Self.logger.error("Store load failed with migration-class error; preserving store: \(initialError.localizedDescription)")
                startupState = .unrecoverable(message: """
                Audara couldn't upgrade its library database for this app version. \
                Your data is intact — nothing has been deleted. \
                Try again, and if this keeps happening, update or reinstall the app without deleting it.
                Error: \(initialError.localizedDescription)
                """)
                return initialContainer
            }

            let recoveryAttempt: URL?
            do {
                recoveryAttempt = try recoverPersistentStoreFiles(at: resolvedStoreURL())
            } catch {
                let message = """
                Audara could not recover its library database.
                Initial load error: \(initialError.localizedDescription)
                Recovery error: \(error.localizedDescription)
                """
                startupState = .unrecoverable(message: message)
                return initialContainer
            }

            let recoveredContainer = configuredContainer(inMemory: false, storeURL: resolvedStoreURL())
            if let recoveryError = loadPersistentStoresSynchronously(for: recoveredContainer) {
                let message = """
                Audara could not recreate its library database after recovery.
                Initial load error: \(initialError.localizedDescription)
                Recreate error: \(recoveryError.localizedDescription)
                """
                startupState = .unrecoverable(message: message)
                return recoveredContainer
            }

            configureViewContext(recoveredContainer.viewContext)
            if let recoveryAttempt {
                startupState = .recovered(
                    recoveryDirectory: recoveryAttempt,
                    message: "Audara reset its local library database after a startup recovery error. Previous store files were moved to \(recoveryAttempt.lastPathComponent)."
                )
            } else {
                startupState = .ready
            }
            return recoveredContainer
        }

        configureViewContext(initialContainer.viewContext)
        startupState = .ready
        return initialContainer
    }

    private func configuredContainer(inMemory: Bool, storeURL: URL?) -> NSPersistentContainer {
        let container = NSPersistentContainer(name: "DataModel")
        let description = NSPersistentStoreDescription()

        if inMemory {
            description.type = NSInMemoryStoreType
        } else if let storeURL {
            description.url = storeURL
            description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            description.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
            description.shouldMigrateStoreAutomatically = true
            description.shouldInferMappingModelAutomatically = true
        }

        container.persistentStoreDescriptions = [description]
        return container
    }

    /// Distinguishes "the store can't be opened with this model" (data intact; a code,
    /// model-version, or mapping problem) from genuine store corruption. Only the latter
    /// may be answered by recover-and-recreate.
    static func isMigrationFailure(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSCocoaErrorDomain else { return false }
        let migrationClassCodes: Set<Int> = [
            NSPersistentStoreIncompatibleVersionHashError,
            NSPersistentStoreIncompatibleSchemaError,
            NSMigrationError,
            NSMigrationConstraintViolationError,
            NSMigrationCancelledError,
            NSMigrationMissingSourceModelError,
            NSMigrationMissingMappingModelError,
            NSMigrationManagerSourceStoreError,
            NSMigrationManagerDestinationStoreError
        ]
        return migrationClassCodes.contains(nsError.code)
    }

    private func resolvedStoreURL() -> URL {
        if let storeURL {
            return storeURL
        }

        return NSPersistentContainer.defaultDirectoryURL().appendingPathComponent("DataModel.sqlite")
    }

    private func loadPersistentStoresSynchronously(for container: NSPersistentContainer) -> Error? {
        let semaphore = DispatchSemaphore(value: 0)
        var loadError: Error?

        container.loadPersistentStores { _, error in
            loadError = error
            semaphore.signal()
        }

        semaphore.wait()
        return loadError
    }

    private func configureViewContext(_ context: NSManagedObjectContext) {
        context.automaticallyMergesChangesFromParent = true
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
    }

    private func recoverPersistentStoreFiles(at storeURL: URL) throws -> URL {
        let timestampFormatter = ISO8601DateFormatter()
        timestampFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = timestampFormatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")

        let recoveryRoot = storeURL.deletingLastPathComponent().appendingPathComponent("RecoveredStores", isDirectory: true)
        let recoveryDirectory = recoveryRoot.appendingPathComponent(timestamp, isDirectory: true)
        try fileManager.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)

        let sidecars = ["", "-wal", "-shm"]
        for suffix in sidecars {
            let sourceURL = URL(fileURLWithPath: storeURL.path + suffix)
            guard fileManager.fileExists(atPath: sourceURL.path) else { continue }
            let destinationURL = recoveryDirectory.appendingPathComponent(sourceURL.lastPathComponent)
            try fileManager.moveItem(at: sourceURL, to: destinationURL)
        }

        return recoveryDirectory
    }
}
