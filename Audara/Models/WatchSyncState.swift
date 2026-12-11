import Foundation
import CoreData

@objc(WatchSyncState)
public class WatchSyncState: NSManagedObject {}

extension WatchSyncState {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<WatchSyncState> {
        NSFetchRequest<WatchSyncState>(entityName: "WatchSyncState")
    }

    @NSManaged public var shouldSync: Bool
    @NSManaged public var onWatch: Bool
    @NSManaged public var state: String
    @NSManaged public var progress: Double
    @NSManaged public var lastError: String?
    @NSManaged public var lastErrorCode: Int32
    @NSManaged public var lastTransferId: String?
    @NSManaged public var updatedAt: Date?
    @NSManaged public var audiobook: Audiobook?
}

