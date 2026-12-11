import XCTest
@testable import Audara

/// P6: a restored backup must not re-finish an item restarted on this device since.
final class BackupRestoreFinishedTests: XCTestCase {
    private let old = Date(timeIntervalSince1970: 1_000)
    private let new = Date(timeIntervalSince1970: 2_000)

    func testRestartedOnDeviceAfterBackupStaysUnfinished() {
        XCTAssertFalse(DataImportService.resolvedFinished(existing: false, imported: true, existingDate: new, importedDate: old))
    }

    func testFinishedInBackupLaterThanDeviceWins() {
        XCTAssertTrue(DataImportService.resolvedFinished(existing: false, imported: true, existingDate: old, importedDate: new))
    }

    func testUnfinishedInNewerBackupUnfinishesDevice() {
        XCTAssertFalse(DataImportService.resolvedFinished(existing: true, imported: false, existingDate: old, importedDate: new))
    }

    func testSameDateKeepsDeviceState() {
        // Mark Unfinished on the device after the backup leaves the date unchanged.
        XCTAssertFalse(DataImportService.resolvedFinished(existing: false, imported: true, existingDate: old, importedDate: old))
        XCTAssertTrue(DataImportService.resolvedFinished(existing: true, imported: false, existingDate: old, importedDate: old))
    }

    func testOnlyBackupHasDateUsesBackup() {
        XCTAssertTrue(DataImportService.resolvedFinished(existing: false, imported: true, existingDate: nil, importedDate: old))
        XCTAssertFalse(DataImportService.resolvedFinished(existing: true, imported: false, existingDate: nil, importedDate: old))
    }

    func testOnlyDeviceHasDateKeepsDevice() {
        XCTAssertFalse(DataImportService.resolvedFinished(existing: false, imported: true, existingDate: old, importedDate: nil))
    }

    func testNeverPlayedAnywhereFinishedEitherSideCounts() {
        XCTAssertTrue(DataImportService.resolvedFinished(existing: false, imported: true, existingDate: nil, importedDate: nil))
        XCTAssertTrue(DataImportService.resolvedFinished(existing: true, imported: false, existingDate: nil, importedDate: nil))
        XCTAssertFalse(DataImportService.resolvedFinished(existing: false, imported: false, existingDate: nil, importedDate: nil))
    }
}
