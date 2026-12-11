import Foundation
import CoreData
import Combine
import AVFoundation

enum ImportError: LocalizedError {
    case fileNotFound
    case unsupportedFileType(String)
    case downloadFailed
    case metadataExtractionFailed
    var errorDescription: String? {
        switch self {
        case .fileNotFound:
            return "File not found"
        case .unsupportedFileType(let ext):
            return "Unsupported file type: .\(ext)"
        case .downloadFailed:
            return "Failed to download file"
        case .metadataExtractionFailed:
            return "Failed to extract audio metadata"
        }
    }
}

// Define a struct to publish progress updates
struct ImportProgress {
    var statusMessage: String = ""
    var batchTotal: Int = 0
    var batchCurrent: Int = 0
    var overallProgress: Double = 0.0

    var currentStep: String = ""
    var stepProgress: Double = 0.0
    var totalSteps: Int = 0
    var currentStepIndex: Int = 0
}

struct ImportBatchResult {
    let successCount: Int
    let failureCount: Int
    let didRejectBecauseImportInProgress: Bool
    let message: String?

    static func completed(successCount: Int, failureCount: Int) -> ImportBatchResult {
        ImportBatchResult(
            successCount: successCount,
            failureCount: failureCount,
            didRejectBecauseImportInProgress: false,
            message: nil
        )
    }

    static func rejectedImportInProgress(
        message: String = "An audiobook import is already in progress."
    ) -> ImportBatchResult {
        ImportBatchResult(
            successCount: 0,
            failureCount: 0,
            didRejectBecauseImportInProgress: true,
            message: message
        )
    }
}

@MainActor
class AudiobookImportService: ObservableObject {
    @Published var progress = ImportProgress()
    @Published var isImporting = false
    
    private let viewContext: NSManagedObjectContext
    private let documentsDirectory: URL
    
    // Track current batch context to compute overall progress
    private var currentBatchIndex: Int = 0 // 0-based index of the file being imported
    private var currentBatchTotal: Int = 0 // total files in the batch
    private let supportedExtensions = ["mp3", "m4a", "m4b", "aac", "wav", "aiff", "flac", "ogg"]

    struct ImportJobSummary: Equatable {
        let title: String
        let fileCount: Int
        let isMultipart: Bool
        let filenames: [String]
        var confidence: ImportConfidence = .confident
        var partIssues: [PartIssue] = []
    }

    /// Whether the detected import plan is safe to run silently, or has a
    /// characteristic that warrants asking the user to confirm the order first.
    enum ImportConfidence: Equatable {
        /// Clean detection: a single file, or a multipart group with sequential
        /// numbering, no gaps, no duplicates, and one consistent pattern.
        case confident
        /// A multipart group was detected but part numbers skip a value
        /// (e.g. 1–6, 8–17 with 7 missing). The book still imports, but a part
        /// may be missing.
        case gapInNumbering(missing: [Int])
        /// Files share a title and folder but ambiguous or duplicate numbering
        /// prevents grouping, so they would import as separate audiobooks.
        case wouldSplitIntoSingles
        /// Files in one folder use inconsistent numbering patterns, so ordering
        /// is low-confidence.
        case mixedNumberPattern

        var needsReview: Bool { self != .confident }
    }

    /// A per-part annotation surfaced on the review screen so the user can see
    /// exactly which files triggered the low-confidence verdict.
    struct PartIssue: Equatable {
        enum Kind: Equatable {
            case missingBefore   // a gap precedes this part
            case duplicateNumber // shares its ordinal with another file
        }
        let filename: String
        let kind: Kind
    }

    struct SourcePartTimelineSummary: Equatable {
        let partIndex: Int
        let startTime: Double
        let duration: Double
    }

    fileprivate enum ImportJob {
        case single(URL)
        case multipart(MultipartImportGroup)

        var displayName: String {
            switch self {
            case .single(let url):
                return url.lastPathComponent
            case .multipart(let group):
                return group.title
            }
        }
    }

    fileprivate struct MultipartImportGroup {
        let title: String
        let urls: [URL]
    }

    private struct MultipartCandidate {
        let url: URL
        let parentPath: String
        let prefix: String
        let ordinal: Int
        let patternIndex: Int   // which detection pattern matched, for mixed-pattern detection
    }

    init(viewContext: NSManagedObjectContext) {
        self.viewContext = viewContext
        self.documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Audiobooks")

        try? FileManager.default.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
    }

    func importAudiobooks(from urls: [URL]) async -> ImportBatchResult {
        await importPlan(analyzeImportJobs(from: urls))
    }

    /// Executes an already-analyzed (and, where required, user-confirmed) import
    /// plan. Callers that need a review step compute the plan with
    /// `analyzeImportJobs`, present it, then pass it here on confirmation.
    func importPlan(_ plan: [PlannedImport]) async -> ImportBatchResult {
        guard !isImporting else {
            return .rejectedImportInProgress()
        }

        let importJobs = plan.map(\.job)

        isImporting = true
        progress.statusMessage = "Importing \(importJobs.count) audiobook\(importJobs.count == 1 ? "" : "s")..."
        progress.batchTotal = importJobs.count
        progress.batchCurrent = 0
        currentBatchTotal = importJobs.count
        currentBatchIndex = 0

        defer {
            isImporting = false
            currentBatchIndex = 0
            currentBatchTotal = 0
            progress.overallProgress = 1.0
            progress.currentStep = ""
        }

        var importedCount = 0
        var failedCount = 0
        
        for (index, job) in importJobs.enumerated() {
            // Establish batch context
            currentBatchIndex = index
            progress.batchCurrent = index + 1
            // Initialize per-file step tracking
            progress.totalSteps = 4
            progress.currentStepIndex = 0
            progress.currentStep = "Preparing \(job.displayName)"
            progress.stepProgress = 0.0
            // For batch, base progress starts at the current index
            progress.overallProgress = Double(index) / Double(max(importJobs.count, 1))
            
            do {
                switch job {
                case .single(let url):
                    try await importSingleAudiobook(from: url)
                case .multipart(let group):
                    try await importMultipartAudiobook(group)
                }
                importedCount += 1
            } catch {
                #if DEBUG
                print("Failed to import \(job.displayName): \(error)")
                #endif
                failedCount += 1
            }
        }

        return .completed(successCount: importedCount, failureCount: failedCount)
    }

    // Centralized step updater to keep single-file and batch progress in sync
    private func setStep(_ name: String, index: Int, total: Int, partial: Double = 0.0) {
        // Clamp values defensively
        let clampedIndex = max(1, min(index, total))
        let clampedPartial = min(max(partial, 0.0), 1.0)
        progress.currentStep = name
        progress.totalSteps = total
        progress.currentStepIndex = clampedIndex
        // Compute overall step progress across steps (0.0...1.0)
        let overall = (Double(clampedIndex - 1) + clampedPartial) / Double(max(total, 1))
        progress.stepProgress = overall
        // If importing a batch, reflect fine-grained per-file progress into overall importProgress
        if currentBatchTotal > 1 {
            progress.overallProgress = (Double(currentBatchIndex) + overall) / Double(currentBatchTotal)
        }
    }

    private func importSingleAudiobook(from url: URL) async throws {
        #if DEBUG
        print("📥 IMPORT: Starting import for: \(url.lastPathComponent)")
        #endif

        // Reject duplicate: if an audiobook whose stored fileURL has the same last path component
        // already exists, skip rather than creating a second row pointing at a different path.
        let sourceLastComponent = url.lastPathComponent
        let fetchRequest: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        let existingBooks = (try? viewContext.fetch(fetchRequest)) ?? []
        let isDuplicate = existingBooks.contains { $0.fileURL?.lastPathComponent == sourceLastComponent }
        if isDuplicate {
            #if DEBUG
            print("⏭️ IMPORT: Skipping duplicate import for '\(sourceLastComponent)' — already in library")
            #endif
            return
        }

        // Track the destination URL for cleanup on failure
        var copiedFileURL: URL?
        defer {
            // Cleanup: Remove the copied file if we didn't successfully save to Core Data
            if let fileURL = copiedFileURL {
                do {
                    try FileManager.default.removeItem(at: fileURL)
                    #if DEBUG
                    print("🧹 IMPORT: Cleaned up orphaned file at \(fileURL.path)")
                    #endif
                } catch {
                    #if DEBUG
                    print("⚠️ IMPORT: Failed to clean up orphaned file: \(error)")
                    #endif
                }
            }
        }
        
        // Start accessing security-scoped resource
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer {
            if hasAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        
        // Validate file exists and is accessible
        guard url.isFileURL && FileManager.default.fileExists(atPath: url.path) else {
            #if DEBUG
            print("❌ IMPORT: File not found: \(url.path)")
            #endif
            throw ImportError.fileNotFound
        }
        
        // Step 1: Validate file type
        setStep("Validating file", index: 1, total: 4)
        let fileExtension = url.pathExtension.lowercased()
        guard supportedExtensions.contains(fileExtension) else {
            #if DEBUG
            print("❌ IMPORT: Unsupported file type: .\(fileExtension)")
            #endif
            throw ImportError.unsupportedFileType(fileExtension)
        }
        
        #if DEBUG
        print("✅ IMPORT: File validation passed for: \(url.lastPathComponent)")
        #endif
        
        // Extract basic filename info
        let originalFilename = url.deletingPathExtension().lastPathComponent
        let title = extractTitleFromFilename(originalFilename)
        let author = extractAuthorFromFilename(originalFilename)
        #if DEBUG
        print("📖 IMPORT: Extracted metadata - Title: '\(title)', Author: '\(author ?? "nil")'")
        #endif
        
        // Create security bookmark for file access persistence
        let bookmarkData = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        #if DEBUG
        print("🔒 IMPORT: Security bookmark created: \(bookmarkData != nil)")
        #endif
        // Prepare final metadata values, allowing embedded tags to override filename parsing
        var finalTitle = title
        var finalAuthor = author
        var finalDescription: String?

        // Step 2: Copy file to app's documents directory
        setStep("Copying file", index: 2, total: 4)
        #if DEBUG
        print("📁 IMPORT: Copying file to app sandbox...")
        #endif
        let destinationURL = try await copyFileToDocuments(from: url, filename: originalFilename, fileExtension: fileExtension)
        copiedFileURL = destinationURL  // Track for cleanup on failure
        #if DEBUG
        print("✅ IMPORT: File copied to: \(destinationURL.path)")
        #endif

        // Step 3: Extract metadata using AVAsset
        setStep("Extracting metadata", index: 3, total: 4)
        #if DEBUG
        print("🎵 IMPORT: Extracting audio metadata...")
        #endif
        let asset = AVURLAsset(url: url) // Use original URL for metadata extraction
        let duration = try await extractDuration(from: asset)
        var artwork = await extractArtwork(from: asset)
        if let basic = await extractBasicStringMetadata(from: asset) {
            if let t = basic.title, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finalTitle = t
            }
            if let a = basic.author, !a.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finalAuthor = a
            }
            if let d = basic.description, !d.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finalDescription = d
            }
        }
        #if DEBUG
        print("📊 IMPORT: Metadata extracted - Duration: \(String(format: "%.1f", duration))s, Artwork: \(artwork != nil), Description: \(finalDescription != nil)")
        #endif

        // Log the actual description value for debugging
        if let desc = finalDescription {
            let preview = desc.prefix(60)
            let isLowQuality = OpenLibraryMetadataService.shared.isLowQualityDescription(desc)
            #if DEBUG
            print("📝 IMPORT: Embedded description: '\(preview)...' (low-quality: \(isLowQuality))")
            #endif
        } else {
            #if DEBUG
            print("📝 IMPORT: Embedded description: nil")
            #endif
        }

        var didAttemptInternetLookup = false
        if shouldLookupInternetMetadata(title: finalTitle, author: finalAuthor, description: finalDescription) {
            do {
                let includeDescription = isMissing(finalDescription)
                let authorLog = finalAuthor ?? "nil"
                #if DEBUG
                print("🌐 IMPORT: Looking up Open Library metadata for '\(finalTitle)' (author=\(authorLog))")
                #endif
                if let metadata = try await OpenLibraryMetadataService.shared.fetchMetadata(title: finalTitle, author: finalAuthor, includeDescription: includeDescription) {
                    applyOpenLibraryMetadata(metadata, title: &finalTitle, author: &finalAuthor, description: &finalDescription)
                    #if DEBUG
                    print("🌐 IMPORT: Open Library metadata applied for '\(finalTitle)'")
                    #endif
                    didAttemptInternetLookup = true  // ✅ Success - don't retry
                } else {
                    #if DEBUG
                    print("🌐 IMPORT: Open Library returned no matches for '\(finalTitle)'")
                    #endif
                    didAttemptInternetLookup = true  // ✅ No results found - don't retry
                }
            } catch let urlError as URLError {
                // Network error - allow retry by not setting the flag
                #if DEBUG
                print("🌐 IMPORT: Open Library network error for '\(finalTitle)': \(urlError.localizedDescription)")
                #endif
                #if DEBUG
                print("🌐 IMPORT: Metadata lookup will retry on next import")
                #endif
                didAttemptInternetLookup = false
            } catch {
                // Other errors (parsing, etc.) - permanent failure, don't retry
                #if DEBUG
                print("🌐 IMPORT: Open Library lookup failed for '\(finalTitle)': \(error)")
                #endif
                didAttemptInternetLookup = true
            }
        } else {
            // All metadata fields are present - no lookup needed
            let hasTitle = !isMissing(finalTitle)
            let hasAuthor = !isMissing(finalAuthor) && !OpenLibraryMetadataService.shared.isLikelyPlaceholderAuthor(finalAuthor)
            let hasDescription = !isMissing(finalDescription)
            #if DEBUG
            print("🌐 IMPORT: Skipping Open Library lookup for '\(finalTitle)' - metadata complete (title: \(hasTitle), author: \(hasAuthor), desc: \(hasDescription))")
            #endif
        }
        
        // Generate placeholder artwork if no embedded cover was found
        if artwork == nil {
            artwork = PlaceholderArtworkGenerator.generate(title: finalTitle, author: finalAuthor)
            #if DEBUG
            print("🎨 IMPORT: No embedded artwork — generated placeholder for '\(finalTitle)'")
            #endif
        }

        // Step 4: Create Core Data entity on main thread
        setStep("Saving to library", index: 4, total: 4)
        let saveSucceeded = await MainActor.run { () -> Bool in
            let audiobook = Audiobook(context: viewContext)
            audiobook.id = UUID()
            audiobook.title = finalTitle
            audiobook.author = finalAuthor
            audiobook.desc = finalDescription
            audiobook.fileURL = destinationURL  // Use copied file URL
            audiobook.duration = duration
            audiobook.currentTime = 0.0
            audiobook.dateAdded = Date()
            audiobook.lastPlayedDate = nil
            audiobook.isCompleted = false
            audiobook.artwork = artwork
            audiobook.securityBookmark = bookmarkData
            audiobook.metadataLookupAttempted = didAttemptInternetLookup

            // Store relative path from Documents root
            let documentsRoot = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            if let relativePath = self.makeRelativePath(from: destinationURL, to: documentsRoot) {
                audiobook.setValue(relativePath, forKey: "localMirrorRelativePath")
            }

            // Initialize watch sync state
            _ = audiobook.getOrCreateSyncState(in: viewContext)

            // Save context first
            do {
                try viewContext.save()
                return true
            } catch {
                #if DEBUG
                print("Failed to save audiobook: \(error)")
                #endif
                viewContext.rollback()
                return false
            }
        }

        guard saveSucceeded else {
            throw ImportError.metadataExtractionFailed
        }

        // Mark file as successfully saved - defer cleanup will skip it
        copiedFileURL = nil
        
        #if DEBUG
        print("🎉 IMPORT: Successfully imported '\(finalTitle)'")
        #endif
    }

    private func importMultipartAudiobook(_ group: MultipartImportGroup) async throws {
        #if DEBUG
        print("📥 IMPORT: Starting multipart import for: \(group.title) (\(group.urls.count) files)")
        #endif

        let audiobookId = UUID()
        let sourcePartsDirectory = StorageService.shared.audiobooksDir()
            .appendingPathComponent(audiobookId.uuidString)
            .appendingPathComponent("SourceParts")
        var copiedDirectory: URL? = sourcePartsDirectory
        defer {
            if let copiedDirectory {
                do {
                    try FileManager.default.removeItem(at: copiedDirectory)
                    #if DEBUG
                    print("🧹 IMPORT: Cleaned up orphaned multipart directory at \(copiedDirectory.path)")
                    #endif
                } catch {
                    #if DEBUG
                    print("⚠️ IMPORT: Failed to clean up multipart directory: \(error)")
                    #endif
                }
            }
        }

        let existingBooks = (try? viewContext.fetch(Audiobook.fetchRequest())) ?? []
        let firstSourceName = group.urls.first?.lastPathComponent
        if let firstSourceName,
           existingBooks.contains(where: { $0.fileURL?.lastPathComponent == firstSourceName || $0.title == group.title }) {
            #if DEBUG
            print("⏭️ IMPORT: Skipping duplicate multipart import for '\(group.title)'")
            #endif
            return
        }

        try FileManager.default.createDirectory(at: sourcePartsDirectory, withIntermediateDirectories: true)

        var copiedParts: [(url: URL, sourceURL: URL, title: String, duration: Double, fileSize: Int64)] = []
        copiedParts.reserveCapacity(group.urls.count)
        var totalDuration: Double = 0
        var finalTitle = group.title
        var finalAuthor: String?
        var finalDescription: String?
        var artwork: Data?

        for (index, sourceURL) in group.urls.enumerated() {
            let hasAccess = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if hasAccess {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
            }

            guard sourceURL.isFileURL && FileManager.default.fileExists(atPath: sourceURL.path) else {
                #if DEBUG
                print("❌ IMPORT: Multipart file not found: \(sourceURL.path)")
                #endif
                throw ImportError.fileNotFound
            }

            let fileExtension = sourceURL.pathExtension.lowercased()
            guard supportedExtensions.contains(fileExtension) else {
                #if DEBUG
                print("❌ IMPORT: Unsupported multipart file type: .\(fileExtension)")
                #endif
                throw ImportError.unsupportedFileType(fileExtension)
            }

            setStep("Copying part \(index + 1) of \(group.urls.count)", index: 2, total: 5, partial: Double(index) / Double(max(group.urls.count, 1)))
            let partFilename = sourcePartFilename(for: sourceURL, index: index)
            let destinationURL = sourcePartsDirectory.appendingPathComponent(partFilename)
            let copiedFileSize = try await copyPartOffMain(from: sourceURL, to: destinationURL)

            setStep("Reading part \(index + 1) metadata", index: 3, total: 5, partial: Double(index) / Double(max(group.urls.count, 1)))
            let asset = AVURLAsset(url: sourceURL)
            let duration = try await extractDuration(from: asset)
            if index == 0 {
                artwork = await extractArtwork(from: asset)
                if let basic = await extractBasicStringMetadata(from: asset) {
                    if let a = basic.author, !a.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        finalAuthor = a
                    }
                    if let d = basic.description, !d.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        finalDescription = d
                    }
                }
            }

            copiedParts.append((
                url: destinationURL,
                sourceURL: sourceURL,
                title: sourceURL.deletingPathExtension().lastPathComponent,
                duration: duration,
                fileSize: copiedFileSize
            ))
            totalDuration += duration
        }

        var didAttemptInternetLookup = false
        if shouldLookupInternetMetadata(title: finalTitle, author: finalAuthor, description: finalDescription) {
            do {
                let includeDescription = isMissing(finalDescription)
                if let metadata = try await OpenLibraryMetadataService.shared.fetchMetadata(title: finalTitle, author: finalAuthor, includeDescription: includeDescription) {
                    applyOpenLibraryMetadata(metadata, title: &finalTitle, author: &finalAuthor, description: &finalDescription)
                }
                didAttemptInternetLookup = true
            } catch let urlError as URLError {
                #if DEBUG
                print("🌐 IMPORT: Open Library network error for multipart '\(finalTitle)': \(urlError.localizedDescription)")
                #endif
                didAttemptInternetLookup = false
            } catch {
                #if DEBUG
                print("🌐 IMPORT: Open Library lookup failed for multipart '\(finalTitle)': \(error)")
                #endif
                didAttemptInternetLookup = true
            }
        }

        // Generate placeholder artwork if no embedded cover was found
        if artwork == nil {
            artwork = PlaceholderArtworkGenerator.generate(title: finalTitle, author: finalAuthor)
            #if DEBUG
            print("🎨 IMPORT: No embedded artwork — generated placeholder for multipart '\(finalTitle)'")
            #endif
        }

        setStep("Saving multipart audiobook", index: 5, total: 5)
        let saveSucceeded = await MainActor.run { () -> Bool in
            let audiobook = Audiobook(context: viewContext)
            audiobook.id = audiobookId
            audiobook.title = finalTitle
            audiobook.author = finalAuthor
            audiobook.desc = finalDescription
            audiobook.fileURL = copiedParts.first?.url
            audiobook.duration = totalDuration
            audiobook.currentTime = 0.0
            audiobook.dateAdded = Date()
            audiobook.lastPlayedDate = nil
            audiobook.isCompleted = false
            audiobook.artwork = artwork
            audiobook.securityBookmark = nil
            audiobook.metadataLookupAttempted = didAttemptInternetLookup

            if let firstURL = copiedParts.first?.url,
               let relativePath = StorageService.shared.makeRelative(firstURL) {
                audiobook.setValue(relativePath, forKey: "localMirrorRelativePath")
            }

            let startTimes = sourcePartStartTimes(for: copiedParts.map(\.duration))
            for (index, part) in copiedParts.enumerated() {
                let sourcePart = AudiobookSourcePart(context: viewContext)
                sourcePart.id = UUID()
                sourcePart.partIndex = Int32(index)
                sourcePart.title = part.title
                sourcePart.fileURL = part.url
                sourcePart.fileRelativePath = StorageService.shared.makeRelative(part.url)
                sourcePart.startTime = startTimes[index]
                sourcePart.duration = part.duration
                sourcePart.fileSize = part.fileSize
                sourcePart.audiobook = audiobook
            }

            _ = audiobook.getOrCreateSyncState(in: viewContext)

            do {
                try viewContext.save()
                return true
            } catch {
                #if DEBUG
                print("Failed to save multipart audiobook: \(error)")
                #endif
                viewContext.rollback()
                return false
            }
        }

        guard saveSucceeded else {
            throw ImportError.metadataExtractionFailed
        }

        copiedDirectory = nil
        #if DEBUG
        print("🎉 IMPORT: Successfully imported multipart audiobook '\(finalTitle)'")
        #endif
    }
    
    // MARK: - Remote imports (Storyteller)

    /// A book downloaded from a remote source, already staged on disk in reading order.
    struct RemoteAudiobookSource {
        let title: String
        let author: String?
        let description: String?
        let artwork: Data?
        /// Staged files in reading order. They are moved (not copied) into the library.
        let files: [URL]
    }

    struct PreparedRemoteAudiobook {
        let audiobook: Audiobook
        /// Durations measured by AVFoundation, same order as the files — Audara's timeline.
        let localDurations: [Double]
        /// Directory owning the moved files; remove it if the caller's save fails.
        let storageDirectory: URL
    }

    /// Moves staged files into library storage and inserts (does not save) the audiobook
    /// with its source parts. Filename/title duplicate checks are deliberately skipped:
    /// remote identity is the caller's responsibility (`ExternalLinkRepository`).
    func prepareRemoteAudiobook(_ source: RemoteAudiobookSource) async throws -> PreparedRemoteAudiobook {
        guard !source.files.isEmpty else { throw ImportError.fileNotFound }
        let audiobookId = UUID()
        let bookDirectory = StorageService.shared.audiobooksDir().appendingPathComponent(audiobookId.uuidString)
        let partsDirectory = bookDirectory.appendingPathComponent("SourceParts")
        var cleanup: URL? = bookDirectory
        defer {
            if let cleanup { try? FileManager.default.removeItem(at: cleanup) }
        }
        try FileManager.default.createDirectory(at: partsDirectory, withIntermediateDirectories: true)

        var moved: [(url: URL, title: String, duration: Double, size: Int64)] = []
        for (index, staged) in source.files.enumerated() {
            let ext = staged.pathExtension.lowercased()
            guard supportedExtensions.contains(ext) else { throw ImportError.unsupportedFileType(ext) }
            let destination = partsDirectory.appendingPathComponent(sourcePartFilename(for: staged, index: index))
            try await movePartOffMain(from: staged, to: destination)
            let duration = try await extractDuration(from: AVURLAsset(url: destination))
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0
            moved.append((destination, staged.deletingPathExtension().lastPathComponent, duration, size))
        }

        var artwork = source.artwork
        if artwork == nil, let first = moved.first {
            artwork = await extractArtwork(from: AVURLAsset(url: first.url))
        }
        if artwork == nil {
            artwork = PlaceholderArtworkGenerator.generate(title: source.title, author: source.author)
        }

        let audiobook = Audiobook(context: viewContext)
        audiobook.id = audiobookId
        audiobook.title = source.title
        audiobook.author = source.author
        audiobook.desc = source.description
        audiobook.fileURL = moved[0].url
        audiobook.duration = moved.reduce(0) { $0 + $1.duration }
        audiobook.currentTime = 0
        audiobook.dateAdded = Date()
        audiobook.lastPlayedDate = nil
        audiobook.isCompleted = false
        audiobook.artwork = artwork
        audiobook.securityBookmark = nil
        // Server metadata is authoritative; never overwrite it from Open Library.
        audiobook.metadataLookupAttempted = true
        if let relative = StorageService.shared.makeRelative(moved[0].url) {
            audiobook.setValue(relative, forKey: "localMirrorRelativePath")
        }
        if moved.count > 1 {
            let starts = sourcePartStartTimes(for: moved.map(\.duration))
            for (index, part) in moved.enumerated() {
                let sourcePart = AudiobookSourcePart(context: viewContext)
                sourcePart.id = UUID()
                sourcePart.partIndex = Int32(index)
                sourcePart.title = part.title
                sourcePart.fileURL = part.url
                sourcePart.fileRelativePath = StorageService.shared.makeRelative(part.url)
                sourcePart.startTime = starts[index]
                sourcePart.duration = part.duration
                sourcePart.fileSize = part.size
                sourcePart.audiobook = audiobook
            }
        }
        _ = audiobook.getOrCreateSyncState(in: viewContext)

        cleanup = nil
        return PreparedRemoteAudiobook(audiobook: audiobook, localDurations: moved.map(\.duration), storageDirectory: bookDirectory)
    }

    // nonisolated: staged downloads can be several GB.
    private nonisolated func movePartOffMain(from source: URL, to destination: URL) async throws {
        try FileManager.default.moveItem(at: source, to: destination)
    }

    // nonisolated: multi-GB synchronous copies must never run on the main actor.
    private nonisolated func copyPartOffMain(from sourceURL: URL, to destinationURL: URL) async throws -> Int64 {
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        return (try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? Int64) ?? 0
    }

    // nonisolated: multi-GB synchronous copies must never run on the main actor.
    private nonisolated func copyFileToDocuments(from sourceURL: URL, filename: String, fileExtension: String) async throws -> URL {
        let fileManager = FileManager.default

        // Use a UUID-prefixed subdirectory so every import gets a unique path.
        // This prevents two Audiobook rows from ever sharing the same file on disk,
        // making delete safe regardless of duplicates.
        let importID = UUID().uuidString
        let perImportDirectory = documentsDirectory.appendingPathComponent(importID)
        try fileManager.createDirectory(at: perImportDirectory, withIntermediateDirectories: true)

        let destinationFilename = "\(filename).\(fileExtension)"
        let destinationURL = perImportDirectory.appendingPathComponent(destinationFilename)

        // Copy file to documents directory
        try fileManager.copyItem(at: sourceURL, to: destinationURL)

        return destinationURL
    }

    private func sourcePartFilename(for sourceURL: URL, index: Int) -> String {
        let ext = sourceURL.pathExtension.isEmpty ? "audio" : sourceURL.pathExtension
        let safeStem = sourceURL.deletingPathExtension().lastPathComponent
        return String(format: "%03d-%@.%@", index + 1, safeStem, ext)
    }
    
    private func extractDuration(from asset: AVAsset) async throws -> Double {
        let durationCMTime = try await asset.load(.duration)
        let duration = CMTimeGetSeconds(durationCMTime)
        
        // Validate duration is valid
        guard duration.isFinite && duration > 0 else {
            throw ImportError.metadataExtractionFailed
        }
        
        return duration
    }
    
    private func extractArtwork(from asset: AVAsset) async -> Data? {
        do {
            let metadata = try await asset.load(.metadata)
            for item in metadata {
                // Look for artwork in common metadata keys
                if let commonKey = item.commonKey, commonKey == AVMetadataKey.commonKeyArtwork {
                    if let artworkData = try? await item.load(.dataValue) {
                        return artworkData
                    }
                }
            }
        } catch {
            #if DEBUG
            print("Failed to extract artwork: \(error)")
            #endif
        }
        return nil
    }

    private struct BasicStringMetadata {
        let title: String?
        let author: String?
        let description: String?
    }

    private func extractBasicStringMetadata(from asset: AVAsset) async -> BasicStringMetadata? {
        do {
            let items = try await asset.load(.metadata)
            var title: String?
            var author: String?
            var description: String?

            for item in items {
                if let key = item.commonKey {
                    if key == .commonKeyTitle {
                        title = (try? await item.load(.stringValue)) ?? title
                        continue
                    }
                    if key == .commonKeyAuthor {
                        author = (try? await item.load(.stringValue)) ?? author
                        continue
                    }
                    if key == .commonKeyArtist {
                        // Many audiobooks store author as artist
                        author = (try? await item.load(.stringValue)) ?? author
                        continue
                    }
                    if key == .commonKeyDescription {
                        description = (try? await item.load(.stringValue)) ?? description
                        continue
                    }
                }

                if item.keySpace == .iTunes {
                    // Prefer identifier-based check for album artist (aART)
                    if item.identifier == .iTunesMetadataAlbumArtist {
                        author = (try? await item.load(.stringValue)) ?? author
                    }
                } else if item.keySpace == .id3 {
                    if let identifier = item.identifier?.rawValue {
                        if identifier.contains("TPE1") || identifier.contains("TPE2") {
                            author = (try? await item.load(.stringValue)) ?? author
                        }
                        if identifier.contains("TIT2") {
                            title = (try? await item.load(.stringValue)) ?? title
                        }
                    }
                }
            }

            return BasicStringMetadata(title: title, author: author, description: description)
        } catch {
            #if DEBUG
            print("Failed to extract basic string metadata: \(error)")
            #endif
            return nil
        }
    }

    private func cleaned(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == true ? nil : trimmed
    }

    private func isMissing(_ value: String?) -> Bool {
        return cleaned(value) == nil
    }

    private func shouldLookupInternetMetadata(title: String, author: String?, description: String?) -> Bool {
        let authorMissing = isMissing(author) || OpenLibraryMetadataService.shared.isLikelyPlaceholderAuthor(author)
        let descriptionLowQuality = isMissing(description) || OpenLibraryMetadataService.shared.isLowQualityDescription(description)
        return isMissing(title) || authorMissing || descriptionLowQuality
    }

    private func applyOpenLibraryMetadata(
        _ metadata: OpenLibraryMetadata,
        title: inout String,
        author: inout String?,
        description: inout String?
    ) {
        if isMissing(title), let fetchedTitle = cleaned(metadata.title) {
            title = fetchedTitle
        }
        let authorMissing = isMissing(author) || OpenLibraryMetadataService.shared.isLikelyPlaceholderAuthor(author)
        if authorMissing, let fetchedAuthor = cleaned(metadata.author) {
            author = fetchedAuthor
        }
        let descriptionLowQuality = isMissing(description) || OpenLibraryMetadataService.shared.isLowQualityDescription(description)
        if descriptionLowQuality {
            // Check if Open Library has a description to offer
            if let fetchedDescription = cleaned(metadata.description) {
                // Open Library has a description - replace the low-quality one
                if let oldDesc = description, !oldDesc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let preview = oldDesc.prefix(40)
                    #if DEBUG
                    print("🌐 IMPORT: Replaced low-quality description '\(preview)...' with Open Library data")
                    #endif
                } else {
                    #if DEBUG
                    print("🌐 IMPORT: Added Open Library description (was missing/empty)")
                    #endif
                }
                description = fetchedDescription
            } else {
                // Open Library has no description - keep what we have (better than nothing)
                if let oldDesc = description, !oldDesc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let preview = oldDesc.prefix(40)
                    #if DEBUG
                    print("⚠️ IMPORT: Open Library has no description - keeping low-quality: '\(preview)...'")
                    #endif
                } else {
                    #if DEBUG
                    print("⚠️ IMPORT: Open Library has no description - description remains empty")
                    #endif
                }
            }
        }
    }
    
    func extractAuthorFromFilename(_ filename: String) -> String? {
        // Look for "Author - Title" format
        let components = filename.components(separatedBy: " - ")
        if components.count >= 2 {
            let possibleAuthor = components[0].trimmingCharacters(in: .whitespacesAndNewlines)
            if possibleAuthor.allSatisfy({ $0.isNumber }) {
                return nil
            }
            return possibleAuthor
        }
        return nil
    }
    
    private func extractTitleFromFilename(_ filename: String) -> String {
        // If we have "Author - Title" format, use the title part
        let components = filename.components(separatedBy: " - ")
        if components.count >= 2 {
            return components[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Otherwise use the whole filename
        return filename.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    private func makeRelativePath(from url: URL, to base: URL) -> String? {
        let basePath = base.path
        let urlPath = url.path
        guard urlPath.hasPrefix(basePath) else { return nil }
        let start = urlPath.index(urlPath.startIndex, offsetBy: basePath.count)
        return String(urlPath[start...].trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }

    /// One planned import: the executable job plus the detection verdict and
    /// per-part annotations used to drive the review screen.
    struct PlannedImport {
        fileprivate let job: ImportJob
        let confidence: ImportConfidence
        let partIssues: [PartIssue]

        var summary: ImportJobSummary {
            switch job {
            case .single(let url):
                return ImportJobSummary(
                    title: url.deletingPathExtension().lastPathComponent,
                    fileCount: 1,
                    isMultipart: false,
                    filenames: [url.lastPathComponent],
                    confidence: confidence,
                    partIssues: partIssues
                )
            case .multipart(let group):
                return ImportJobSummary(
                    title: group.title,
                    fileCount: group.urls.count,
                    isMultipart: true,
                    filenames: group.urls.map(\.lastPathComponent),
                    confidence: confidence,
                    partIssues: partIssues
                )
            }
        }
    }

    /// Backward-compatible: strips the analysis and returns only executable jobs.
    private func makeImportJobs(from urls: [URL]) -> [ImportJob] {
        analyzeImportJobs(from: urls).map(\.job)
    }

    /// Builds the full import plan, retaining low-confidence groups (gaps,
    /// duplicate numbering, mixed patterns) so the caller can offer a review
    /// step instead of silently importing or splitting.
    func analyzeImportJobs(from urls: [URL]) -> [PlannedImport] {
        let supported = urls.filter { supportedExtensions.contains($0.pathExtension.lowercased()) }
        let unsupported = urls.filter { !supportedExtensions.contains($0.pathExtension.lowercased()) }
        let candidates = supported.compactMap(makeMultipartCandidate)
        // Group by folder + title prefix only (NOT by number), so that files
        // that clearly belong together but have duplicate/ambiguous numbers are
        // still seen as one candidate group rather than disappearing into singles.
        let grouped = Dictionary(grouping: candidates) { "\($0.parentPath)|\($0.prefix.lowercased())" }

        var groupedPaths = Set<String>()
        var plans: [PlannedImport] = []

        for groupCandidates in grouped.values {
            guard groupCandidates.count >= 2 else { continue }

            let sorted = groupCandidates.sorted { lhs, rhs in
                if lhs.ordinal == rhs.ordinal {
                    return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
                }
                return lhs.ordinal < rhs.ordinal
            }
            let title = displayTitle(fromMultipartPrefix: sorted[0].prefix)
            let ordinals = sorted.map(\.ordinal)
            let uniqueOrdinals = Set(ordinals)

            // --- Would-split: duplicate numbers within the group ---
            if uniqueOrdinals.count != sorted.count {
                var seen = Set<Int>()
                var duplicates = Set<Int>()
                for ordinal in ordinals where !seen.insert(ordinal).inserted { duplicates.insert(ordinal) }
                let issues = sorted
                    .filter { duplicates.contains($0.ordinal) }
                    .map { PartIssue(filename: $0.url.lastPathComponent, kind: .duplicateNumber) }
                plans.append(PlannedImport(
                    job: .multipart(MultipartImportGroup(title: title, urls: sorted.map(\.url))),
                    confidence: .wouldSplitIntoSingles,
                    partIssues: issues
                ))
                sorted.forEach { groupedPaths.insert($0.url.path) }
                continue
            }

            // --- Mixed pattern: inconsistent numbering styles in one folder ---
            if Set(sorted.map(\.patternIndex)).count > 1 {
                plans.append(PlannedImport(
                    job: .multipart(MultipartImportGroup(title: title, urls: sorted.map(\.url))),
                    confidence: .mixedNumberPattern,
                    partIssues: []
                ))
                sorted.forEach { groupedPaths.insert($0.url.path) }
                continue
            }

            // --- Gap: unique but non-contiguous ordinals ---
            let expectedCount = (ordinals.max() ?? 0) - (ordinals.min() ?? 0) + 1
            if expectedCount != sorted.count {
                let present = uniqueOrdinals
                let missing = ((ordinals.min() ?? 0)...(ordinals.max() ?? 0)).filter { !present.contains($0) }
                var issues: [PartIssue] = []
                for candidate in sorted where missing.contains(candidate.ordinal - 1) {
                    issues.append(PartIssue(filename: candidate.url.lastPathComponent, kind: .missingBefore))
                }
                plans.append(PlannedImport(
                    job: .multipart(MultipartImportGroup(title: title, urls: sorted.map(\.url))),
                    confidence: .gapInNumbering(missing: missing),
                    partIssues: issues
                ))
                sorted.forEach { groupedPaths.insert($0.url.path) }
                continue
            }

            // --- Confident: sequential, unique, single pattern ---
            plans.append(PlannedImport(
                job: .multipart(MultipartImportGroup(title: title, urls: sorted.map(\.url))),
                confidence: .confident,
                partIssues: []
            ))
            sorted.forEach { groupedPaths.insert($0.url.path) }
        }

        let singlePlans = supported
            .filter { !groupedPaths.contains($0.path) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { PlannedImport(job: .single($0), confidence: .confident, partIssues: []) }

        plans.sort { $0.job.displayName.localizedStandardCompare($1.job.displayName) == .orderedAscending }
        plans.append(contentsOf: singlePlans)
        plans.append(contentsOf: unsupported.map {
            PlannedImport(job: .single($0), confidence: .confident, partIssues: [])
        })
        return plans
    }

    private func makeMultipartCandidate(from url: URL) -> MultipartCandidate? {
        let stem = url.deletingPathExtension().lastPathComponent
        let nsStem = stem as NSString
        let patterns = [
            #"^(.*?)(?:\s*[-_]\s*|\s+)(?:part|pt|track|trk|chapter|ch|disc|cd)?\s*(\d{1,4})$"#,
            #"^(.*?)(\d{3,4})$"#
        ]

        for (patternIndex, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(location: 0, length: nsStem.length)
            guard let match = regex.firstMatch(in: stem, options: [], range: range),
                  match.numberOfRanges == 3 else { continue }

            let prefix = nsStem.substring(with: match.range(at: 1))
                .trimmingCharacters(in: CharacterSet(charactersIn: " -_"))
            let ordinalText = nsStem.substring(with: match.range(at: 2))
            guard prefix.count >= 3, let ordinal = Int(ordinalText), ordinal > 0 else { continue }

            return MultipartCandidate(
                url: url,
                parentPath: url.deletingLastPathComponent().standardizedFileURL.path,
                prefix: prefix,
                ordinal: ordinal,
                patternIndex: patternIndex
            )
        }

        return nil
    }

    private func displayTitle(fromMultipartPrefix prefix: String) -> String {
        prefix.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sourcePartStartTimes(for durations: [Double]) -> [Double] {
        var cumulativeStart = 0.0
        return durations.map { duration in
            defer { cumulativeStart += duration }
            return cumulativeStart
        }
    }
}

extension AudiobookImportService {
    func forceImportInProgressForTesting(progress: ImportProgress = ImportProgress()) {
        isImporting = true
        self.progress = progress
    }

    func resetForTesting() {
        isImporting = false
        progress = ImportProgress()
        currentBatchIndex = 0
        currentBatchTotal = 0
    }

    func plannedImportJobsForTesting(from urls: [URL]) -> [ImportJobSummary] {
        analyzeImportJobs(from: urls).map(\.summary)
    }

    func sourcePartTimelineForTesting(durations: [Double]) -> [SourcePartTimelineSummary] {
        let startTimes = sourcePartStartTimes(for: durations)
        return durations.enumerated().map { index, duration in
            SourcePartTimelineSummary(
                partIndex: index,
                startTime: startTimes[index],
                duration: duration
            )
        }
    }
}
