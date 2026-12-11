import XCTest
import CoreData
@testable import Audara

@MainActor
final class AudiobookImportServiceTests: XCTestCase {

    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!
    private var importService: AudiobookImportService!

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
        importService = AudiobookImportService(viewContext: context)
    }

    override func tearDown() {
        importService.resetForTesting()
        importService = nil
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    func testImportAudiobooks_WhenImportAlreadyRunning_RejectsWithoutMutatingProgress() async {
        let expectedProgress = ImportProgress(
            statusMessage: "Importing 2 audiobooks...",
            batchTotal: 2,
            batchCurrent: 1,
            overallProgress: 0.5,
            currentStep: "Copying file",
            stepProgress: 0.5,
            totalSteps: 4,
            currentStepIndex: 2
        )
        importService.forceImportInProgressForTesting(progress: expectedProgress)

        let result = await importService.importAudiobooks(from: [URL(fileURLWithPath: "/tmp/second.m4b")])

        XCTAssertTrue(result.didRejectBecauseImportInProgress)
        XCTAssertEqual(result.message, "An audiobook import is already in progress.")
        XCTAssertEqual(importService.progress.statusMessage, expectedProgress.statusMessage)
        XCTAssertEqual(importService.progress.batchTotal, expectedProgress.batchTotal)
        XCTAssertEqual(importService.progress.batchCurrent, expectedProgress.batchCurrent)
        XCTAssertEqual(importService.progress.overallProgress, expectedProgress.overallProgress, accuracy: 0.0001)
        XCTAssertEqual(importService.progress.currentStep, expectedProgress.currentStep)
        XCTAssertEqual(importService.progress.stepProgress, expectedProgress.stepProgress, accuracy: 0.0001)
        XCTAssertEqual(importService.progress.totalSteps, expectedProgress.totalSteps)
        XCTAssertEqual(importService.progress.currentStepIndex, expectedProgress.currentStepIndex)
    }

    func testLibraryViewModel_WhenImportAlreadyRunning_ShowsBusyMessage() async {
        importService.forceImportInProgressForTesting()
        let viewModel = LibraryViewModel(viewContext: context, importService: importService)

        viewModel.importAudiobooks(from: [URL(fileURLWithPath: "/tmp/second.m4b")])
        await Task.yield()

        XCTAssertEqual(viewModel.importError, "An audiobook import is already in progress.")
        XCTAssertNil(viewModel.importSuccess)
    }

    func testPlannedImportJobs_GroupsJoylandNumericPartsIntoOneMultipartAudiobook() {
        let folder = URL(fileURLWithPath: "/tmp/JoylandImport", isDirectory: true)
        let urls = [3, 1, 10, 2, 5, 4, 7, 6, 9, 8].map {
            folder.appendingPathComponent(String(format: "Joyland - %03d.mp3", $0))
        }

        let jobs = importService.plannedImportJobsForTesting(from: urls)

        XCTAssertEqual(jobs.count, 1)
        XCTAssertEqual(jobs[0].title, "Joyland")
        XCTAssertEqual(jobs[0].fileCount, 10)
        XCTAssertTrue(jobs[0].isMultipart)
        XCTAssertEqual(
            jobs[0].filenames,
            (1...10).map { String(format: "Joyland - %03d.mp3", $0) }
        )
    }

    func testPlannedImportJobs_KeepsUnrelatedSelectionsSeparateWhileGroupingMatchingParts() {
        let folder = URL(fileURLWithPath: "/tmp/MixedImport", isDirectory: true)
        let urls = [
            folder.appendingPathComponent("Standalone Novel.mp3"),
            folder.appendingPathComponent("Joyland - 002.mp3"),
            folder.appendingPathComponent("Another Book.mp3"),
            folder.appendingPathComponent("Joyland - 001.mp3")
        ]

        let jobs = importService.plannedImportJobsForTesting(from: urls)

        XCTAssertEqual(jobs.map(\.title), ["Joyland", "Another Book", "Standalone Novel"])
        XCTAssertEqual(jobs.map(\.isMultipart), [true, false, false])
        XCTAssertEqual(jobs[0].filenames, ["Joyland - 001.mp3", "Joyland - 002.mp3"])
    }

    // MARK: - Confidence / review detection

    func testPlannedImportJobs_CleanSequentialGroup_IsConfident() {
        let folder = URL(fileURLWithPath: "/tmp/CleanImport", isDirectory: true)
        let urls = (1...17).map {
            folder.appendingPathComponent(String(format: "The Body Keeps the Score – Part %02d.mp3", $0))
        }

        let jobs = importService.plannedImportJobsForTesting(from: urls)

        XCTAssertEqual(jobs.count, 1)
        XCTAssertEqual(jobs[0].fileCount, 17)
        XCTAssertTrue(jobs[0].isMultipart)
        XCTAssertEqual(jobs[0].confidence, .confident)
        XCTAssertFalse(jobs[0].confidence.needsReview)
        XCTAssertTrue(jobs[0].partIssues.isEmpty)
    }

    func testPlannedImportJobs_GapInNumbering_FlagsMissingPartsForReview() {
        let folder = URL(fileURLWithPath: "/tmp/GapImport", isDirectory: true)
        // Parts 1–6 and 8–10; part 7 is missing.
        let present = [1, 2, 3, 4, 5, 6, 8, 9, 10]
        let urls = present.map {
            folder.appendingPathComponent(String(format: "Gapped Book - %03d.mp3", $0))
        }

        let jobs = importService.plannedImportJobsForTesting(from: urls)

        XCTAssertEqual(jobs.count, 1)
        XCTAssertTrue(jobs[0].isMultipart)
        XCTAssertEqual(jobs[0].fileCount, 9)
        XCTAssertEqual(jobs[0].confidence, .gapInNumbering(missing: [7]))
        XCTAssertTrue(jobs[0].confidence.needsReview)
        // The file numbered 8 sits after the gap, so it carries the annotation.
        XCTAssertEqual(jobs[0].partIssues.map(\.kind), [.missingBefore])
        XCTAssertEqual(jobs[0].partIssues.first?.filename, "Gapped Book - 008.mp3")
    }

    func testPlannedImportJobs_DuplicateNumbers_FlagsWouldSplitForReview() {
        let folder = URL(fileURLWithPath: "/tmp/DupeImport", isDirectory: true)
        // "Dual Book - 002" and "Dual Book - part 2" both resolve to ordinal 2,
        // sharing the same prefix — a genuine duplicate-number collision.
        let urls = [
            folder.appendingPathComponent("Dual Book - 001.mp3"),
            folder.appendingPathComponent("Dual Book - 002.mp3"),
            folder.appendingPathComponent("Dual Book - part 2.mp3")
        ]

        let jobs = importService.plannedImportJobsForTesting(from: urls)

        // Previously these would have silently split into singles; now they are
        // retained as one reviewable group.
        XCTAssertEqual(jobs.count, 1)
        XCTAssertTrue(jobs[0].isMultipart)
        XCTAssertEqual(jobs[0].confidence, .wouldSplitIntoSingles)
        XCTAssertTrue(jobs[0].confidence.needsReview)
        XCTAssertTrue(jobs[0].partIssues.allSatisfy { $0.kind == .duplicateNumber })
        XCTAssertEqual(jobs[0].partIssues.count, 2)
    }

    func testPlannedImportJobs_MixedNumberPatterns_FlagsForReview() {
        let folder = URL(fileURLWithPath: "/tmp/MixedPatternImport", isDirectory: true)
        // "Patchy Book - Part N" matches the labeled/separator pattern (index 0),
        // while "Patchy Book123" (digits fused to the title, no separator) only
        // matches the bare-digits pattern (index 1) — a genuine mixed pattern.
        let urls = [
            folder.appendingPathComponent("Patchy Book - Part 1.mp3"),
            folder.appendingPathComponent("Patchy Book - Part 2.mp3"),
            folder.appendingPathComponent("Patchy Book123.mp3")
        ]

        let jobs = importService.plannedImportJobsForTesting(from: urls)

        XCTAssertEqual(jobs.count, 1)
        XCTAssertTrue(jobs[0].isMultipart)
        XCTAssertEqual(jobs[0].confidence, .mixedNumberPattern)
        XCTAssertTrue(jobs[0].confidence.needsReview)
    }

    func testImportAudiobooks_CleanGroup_DoesNotTriggerReview() {
        let folder = URL(fileURLWithPath: "/tmp/CleanGate", isDirectory: true)
        let urls = (1...5).map {
            folder.appendingPathComponent(String(format: "Clean Gate - %03d.mp3", $0))
        }
        let viewModel = LibraryViewModel(viewContext: context, importService: importService)

        viewModel.importAudiobooks(from: urls)

        XCTAssertNil(viewModel.pendingReview, "A clean sequential group should import without a review step")
    }

    func testImportAudiobooks_UncertainGroup_TriggersReviewInsteadOfImporting() {
        let folder = URL(fileURLWithPath: "/tmp/UncertainGate", isDirectory: true)
        let urls = [1, 2, 3, 5].map { // missing 4
            folder.appendingPathComponent(String(format: "Uncertain Gate - %03d.mp3", $0))
        }
        let viewModel = LibraryViewModel(viewContext: context, importService: importService)

        viewModel.importAudiobooks(from: urls)

        XCTAssertNotNil(viewModel.pendingReview, "A gapped group should surface a review step")
        XCTAssertEqual(viewModel.pendingReview?.reviewableSummaries.count, 1)
    }

    func testSourcePartTimeline_UsesCumulativePartDurations() {
        let timeline = importService.sourcePartTimelineForTesting(durations: [125.5, 3600.0, 42.25])

        XCTAssertEqual(
            timeline,
            [
                AudiobookImportService.SourcePartTimelineSummary(partIndex: 0, startTime: 0.0, duration: 125.5),
                AudiobookImportService.SourcePartTimelineSummary(partIndex: 1, startTime: 125.5, duration: 3600.0),
                AudiobookImportService.SourcePartTimelineSummary(partIndex: 2, startTime: 3725.5, duration: 42.25)
            ]
        )
    }
}
