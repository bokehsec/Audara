import XCTest
import CoreData
@testable import Audara

/// Download fixes 4 and 7: no second download for an episode whose task may still be
/// running after a background relaunch, and the orphan scan leaves just-arrived files.
@MainActor
final class DownloadRelaunchAndOrphanTests: XCTestCase {

    // MARK: - Fix 4: background relaunch

    func testDownloadingRowIsLeftAloneUntilLiveTasksAreChecked() {
        XCTAssertTrue(PodcastDownloadManager.mayHaveUntrackedLiveTask(
            status: "downloading", hasResumedPendingDownloads: false))
    }

    func testDownloadingRowCanRestartOnceLiveTasksAreChecked() {
        XCTAssertFalse(PodcastDownloadManager.mayHaveUntrackedLiveTask(
            status: "downloading", hasResumedPendingDownloads: true))
    }

    func testOtherStatesAreNeverBlocked() {
        for status in [nil, "queued", "failed", "completed", "cancelled"] as [String?] {
            XCTAssertFalse(PodcastDownloadManager.mayHaveUntrackedLiveTask(
                status: status, hasResumedPendingDownloads: false), "\(status ?? "nil")")
        }
    }

    // MARK: - Fix 7: orphan scan grace period

    func testJustArrivedFileIsNotOldEnough() {
        let now = Date()
        XCTAssertFalse(StorageService.isOldEnoughForOrphanDeletion(modified: now, now: now))
        XCTAssertFalse(StorageService.isOldEnoughForOrphanDeletion(
            modified: now.addingTimeInterval(-59 * 60), now: now))
    }

    func testOldFileIsOldEnough() {
        let now = Date()
        XCTAssertTrue(StorageService.isOldEnoughForOrphanDeletion(
            modified: now.addingTimeInterval(-61 * 60), now: now))
    }

    func testUnknownDateIsKept() {
        XCTAssertFalse(StorageService.isOldEnoughForOrphanDeletion(modified: nil, now: Date()))
    }

    func testOrphanScanKeepsFreshFileAndDeletesOldOne() throws {
        let storage = StorageService.shared
        let dir = storage.podcastsDir().appendingPathComponent("orphan-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fresh = dir.appendingPathComponent("fresh.mp3")
        let old = dir.appendingPathComponent("old.mp3")
        try Data(repeating: 1, count: 16).write(to: fresh)
        try Data(repeating: 2, count: 16).write(to: old)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-2 * 60 * 60)], ofItemAtPath: old.path)

        let controller = PersistenceController(inMemory: true)
        _ = storage.deleteOrphanedPodcastFiles(context: controller.viewContext)

        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "just-arrived file must survive")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "old unknown file is an orphan")
    }
}
