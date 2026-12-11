import Foundation
import CoreData

@objc(SegmentSyncState)
public class SegmentSyncState: NSManagedObject {}

extension SegmentSyncState {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<SegmentSyncState> {
        NSFetchRequest<SegmentSyncState>(entityName: "SegmentSyncState")
    }

    @NSManaged public var shouldSync: Bool
    @NSManaged public var onWatch: Bool
    @NSManaged public var state: String
    @NSManaged public var progress: Double
    @NSManaged public var lastError: String?
    @NSManaged public var lastErrorCode: Int32
    @NSManaged public var priority: Int32
    @NSManaged public var updatedAt: Date?
    @NSManaged public var lastTransferId: String?
    @NSManaged public var segment: AudiobookSegment?
}
