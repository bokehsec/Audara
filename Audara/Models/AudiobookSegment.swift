import Foundation
import CoreData

@objc(AudiobookSegment)
public class AudiobookSegment: NSManagedObject {}

extension AudiobookSegment {
    @nonobjc public class func fetchRequest() -> NSFetchRequest<AudiobookSegment> {
        NSFetchRequest<AudiobookSegment>(entityName: "AudiobookSegment")
    }

    @NSManaged public var id: UUID?
    @NSManaged public var segmentIndex: Int32
    @NSManaged public var title: String?
    @NSManaged public var fileURL: URL?
    @NSManaged public var fileRelativePath: String?
    @NSManaged public var startTime: Double
    @NSManaged public var duration: Double
    @NSManaged public var fileSize: Int64
    @NSManaged public var isChapterBased: Bool
    @NSManaged public var chapterTitle: String?
    @NSManaged public var audiobook: Audiobook?
    @NSManaged public var watchSyncState: SegmentSyncState?
}
