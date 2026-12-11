import SwiftUI
import Foundation
import CoreData
import os

private let logLibrary = Logger(subsystem: "com.audara.app", category: "library")
import UniformTypeIdentifiers
import Combine
import AVFoundation
import CoreMedia
import PhotosUI
import MediaPlayer

enum SortOption: String, CaseIterable {
    case lastPlayed = "Last Played"
    case dateAdded = "Date Added"
    case title = "Title"
}

/// Listening-state filter for the audiobook library.
///
/// Mirrors the `EpisodeFilter` pattern used by the podcast episode list so the
/// two libraries read the same way. Each case maps to a Core Data predicate over
/// fields `Audiobook` already has — there is no separate stored collection.
enum LibraryFilter: String, CaseIterable {
    case all = "All"
    case inProgress = "In Progress"
    case notStarted = "Not Started"
    case finished = "Finished"

    var systemImage: String {
        switch self {
        case .all: return "list.bullet"
        case .inProgress: return "book.fill"
        case .notStarted: return "circle"
        case .finished: return "checkmark.circle.fill"
        }
    }

    /// `nil` for `.all` (no narrowing); otherwise the listening-state predicate.
    ///
    /// "In progress" and "not started" both require `isCompleted == NO` so a
    /// finished book never appears in two segments at once.
    var predicate: NSPredicate? {
        switch self {
        case .all:
            return nil
        case .inProgress:
            return NSPredicate(format: "isCompleted == NO AND currentTime > 0")
        case .notStarted:
            return NSPredicate(format: "isCompleted == NO AND currentTime <= 0")
        case .finished:
            return NSPredicate(format: "isCompleted == YES")
        }
    }

    /// Empty-state copy shown when this segment has no audiobooks.
    var emptyMessage: String {
        switch self {
        case .all: return "Import an audiobook to start listening."
        case .inProgress: return "Audiobooks you've started will appear here."
        case .notStarted: return "Audiobooks you haven't started will appear here."
        case .finished: return "Audiobooks you've finished will appear here."
        }
    }
}

/// Holds an analyzed-but-not-yet-confirmed import plan for the review sheet.
/// The raw `plan` is passed back to the service opaquely on confirm; the view
/// renders from `summaries`.
struct ImportReviewPlan: Identifiable {
    let id = UUID()
    let plan: [AudiobookImportService.PlannedImport]

    /// Only the summaries that need the user's attention, in display order.
    var reviewableSummaries: [AudiobookImportService.ImportJobSummary] {
        plan.map(\.summary).filter { $0.confidence.needsReview }
    }

    /// Count of clean audiobooks that will import alongside the reviewed ones.
    var confidentCount: Int {
        plan.map(\.summary).filter { !$0.confidence.needsReview }.count
    }
}

@MainActor
class LibraryViewModel: ObservableObject {
    @Published var audiobooks: [Audiobook] = []
    /// Complete listening shortcuts, independently ordered from the management list.
    @Published private(set) var inProgressAudiobooks: [Audiobook] = []
    @Published var sortOption: SortOption = .lastPlayed {
        didSet {
            UserDefaults.standard.set(sortOption.rawValue, forKey: "LibrarySortOption")
        }
    }
    @Published var filterOption: LibraryFilter = .all {
        didSet {
            UserDefaults.standard.set(filterOption.rawValue, forKey: "LibraryFilterOption")
        }
    }

    /// Per-filter counts driving the chip badges and the control's visibility.
    ///
    /// Populated by `refreshFilterCounts()` off the synchronous init path — see
    /// the note there. Empty until the first refresh lands, which reads as
    /// "no badges yet" rather than as wrong counts.
    @Published private(set) var filterCounts: [LibraryFilter: Int] = [:]

    /// The filter control earns its space only once it would actually split the
    /// library. With every book in one state (a brand-new 3-book library, say)
    /// the chips say nothing the list doesn't, so the row stays hidden.
    var shouldShowFilterControl: Bool {
        // Never hide the control while it's the only way out of a narrowed
        // view. A persisted filter can outlive the books that populated it
        // (finish a book, delete it, relaunch) — hiding the chips then would
        // strand the user on an empty segment with no way back to "All".
        if filterOption != .all { return true }

        return LibraryFilter.allCases
            .filter { $0 != .all && (filterCounts[$0] ?? 0) > 0 }
            .count > 1
    }
    @Published var isImporting = false
    @Published var importError: String?
    @Published var importSuccess: String?

    /// When detection is uncertain about part order, the analyzed plan is held
    /// here to drive the review sheet. `nil` means no review is pending.
    @Published var pendingReview: ImportReviewPlan?
    
    // Single published struct for import progress (1 invalidation instead of 10)
    @Published var importState = ImportProgress()

    private let viewContext: NSManagedObjectContext
    private var cancellables = Set<AnyCancellable>()
    private let importService: AudiobookImportService
    private var metadataEnrichmentInProgress = false
    private let metadataRetryMigrationKey = "MetadataLookupRetryNormalizedTitleV1"
    private var artworkWarmupTask: Task<Void, Never>?
    private var libraryRefreshTask: Task<Void, Never>?
    private var warmedArtworkIDs: Set<NSManagedObjectID> = []

    init(viewContext: NSManagedObjectContext, importService: AudiobookImportService? = nil) {
        self.viewContext = viewContext
        self.importService = importService ?? AudiobookImportService(viewContext: viewContext)

        if let saved = UserDefaults.standard.string(forKey: "LibrarySortOption"),
           let option = SortOption(rawValue: saved) {
            self.sortOption = option
        }

        if let savedFilter = UserDefaults.standard.string(forKey: "LibraryFilterOption"),
           let filter = LibraryFilter(rawValue: savedFilter) {
            self.filterOption = filter
        }

        setupBindings()

        // Load audiobooks synchronously to prevent empty state flicker on app launch
        // This is safe and fast for typical library sizes (1-15 books = ~5-15ms)
        loadAudiobooks()
    }

    deinit {
        artworkWarmupTask?.cancel()
        libraryRefreshTask?.cancel()
    }
    
    private func setupBindings() {
        importService.$isImporting
            .assign(to: &$isImporting)
        
        importService.$progress
            .assign(to: &$importState)

        // This is the main-queue view context, including merges from background sync.
        NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: viewContext)
            .sink { [weak self] notification in
                self?.handleAudiobookChanges(notification)
            }
            .store(in: &cancellables)
    }

    private func handleAudiobookChanges(_ notification: Notification) {
        let changes = notification.userInfo ?? [:]
        let structuralKeys = [NSInsertedObjectsKey, NSDeletedObjectsKey, NSRefreshedObjectsKey, NSInvalidatedObjectsKey]
        let structuralChange = structuralKeys.contains { key in
            (changes[key] as? Set<NSManagedObject>)?.contains(where: { $0 is Audiobook }) == true
        }
        let updated = changes[NSUpdatedObjectsKey] as? Set<NSManagedObject> ?? []
        let presentationKeys: Set<String> = ["id", "title", "author", "artwork", "duration", "dateAdded", "lastPlayedDate", "isCompleted", "externalLink"]
        let requiresRefresh = structuralChange || changes[NSInvalidatedAllObjectsKey] != nil || updated.contains { object in
            if object is ExternalBookLink { return true }
            guard let audiobook = object as? Audiobook else { return false }
            let keys = Set(audiobook.changedValuesForCurrentEvent().keys)
            if keys.isEmpty || !keys.isDisjoint(with: presentationKeys) { return true }
            guard keys.contains("currentTime") else { return false }

            // Progress renders through the observed cards. Refetch only when it crosses
            // a membership boundary, rather than on each position update.
            let isInProgress = !audiobook.isCompleted && audiobook.currentTime > 0
            let wasInProgress = inProgressAudiobooks.contains { $0.objectID == audiobook.objectID }
            let matchesFilter = filterOption.predicate?.evaluate(with: audiobook) ?? true
            let wasInList = audiobooks.contains { $0.objectID == audiobook.objectID }
            return isInProgress != wasInProgress || matchesFilter != wasInList
        }
        guard requiresRefresh else { return }
        libraryRefreshTask?.cancel()
        libraryRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            self?.loadAudiobooks(refreshMetadata: false)
        }
    }

    func loadAudiobooks(refreshMetadata: Bool = true) {
        let interval = PerformanceLogger.shared.beginInterval(
            "LibraryViewModel.loadAudiobooks",
            metadata: "sort=\(sortOption.rawValue), filter=\(filterOption.rawValue)"
        )
        var resultCount = 0
        defer {
            PerformanceLogger.shared.endInterval(interval, result: "count=\(resultCount)")
        }

        let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
        request.predicate = filterOption.predicate

        switch sortOption {
        case .lastPlayed:
            request.sortDescriptors = [
                NSSortDescriptor(keyPath: \Audiobook.lastPlayedDate, ascending: false),
                NSSortDescriptor(keyPath: \Audiobook.dateAdded, ascending: false)
            ]
        case .dateAdded:
            request.sortDescriptors = [NSSortDescriptor(keyPath: \Audiobook.dateAdded, ascending: false)]
        case .title:
            request.sortDescriptors = [
                NSSortDescriptor(keyPath: \Audiobook.title, ascending: true),
                NSSortDescriptor(keyPath: \Audiobook.dateAdded, ascending: false)
            ]
        }

        request.fetchBatchSize = 20
        request.includesPropertyValues = true
        request.includesSubentities = false

        do {
            let fetchedAudiobooks = try viewContext.fetch(request)
            resultCount = fetchedAudiobooks.count
            audiobooks = fetchedAudiobooks

            let progressRequest: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
            progressRequest.predicate = LibraryFilter.inProgress.predicate
            progressRequest.sortDescriptors = [
                NSSortDescriptor(keyPath: \Audiobook.lastPlayedDate, ascending: false),
                NSSortDescriptor(keyPath: \Audiobook.dateAdded, ascending: false)
            ]
            progressRequest.fetchBatchSize = 20
            inProgressAudiobooks = try viewContext.fetch(progressRequest).sorted { lhs, rhs in
                let lhsPlayed = lhs.lastPlayedDate ?? .distantPast
                let rhsPlayed = rhs.lastPlayedDate ?? .distantPast
                if lhsPlayed != rhsPlayed { return lhsPlayed > rhsPlayed }
                let lhsAdded = lhs.dateAdded ?? .distantPast
                let rhsAdded = rhs.dateAdded ?? .distantPast
                if lhsAdded != rhsAdded { return lhsAdded > rhsAdded }
                return lhs.playableId.uuidString < rhs.playableId.uuidString
            }
            warmArtworkCache(for: fetchedAudiobooks)
            if refreshMetadata {
                performMetadataLookupRetryMigrationIfNeeded()
                enqueueMetadataLookupIfNeeded()
            }
            scheduleFilterCountsRefresh()
        } catch {
            #if DEBUG
            print("Failed to fetch audiobooks: \(error)")
            #endif
            audiobooks = []
            inProgressAudiobooks = []
        }
    }

    /// Recomputes `filterCounts` without blocking the caller.
    ///
    /// `loadAudiobooks()` runs synchronously from `init` to avoid an empty-state
    /// flicker on launch, so the per-filter counts deliberately do *not* ride
    /// along on that path — they hop to the next runloop turn instead. The chips
    /// are hidden until counts arrive, so a late refresh reads as "no control
    /// yet", never as wrong numbers.
    private func scheduleFilterCountsRefresh() {
        Task { @MainActor [weak self] in
            self?.refreshFilterCounts()
        }
    }

    /// Counts are `count(for:)` fetches — they never materialize objects.
    private func refreshFilterCounts() {
        var counts: [LibraryFilter: Int] = [:]
        for filter in LibraryFilter.allCases {
            let request: NSFetchRequest<Audiobook> = Audiobook.fetchRequest()
            request.predicate = filter.predicate
            request.includesSubentities = false
            do {
                counts[filter] = try viewContext.count(for: request)
            } catch {
                logLibrary.error("Filter count fetch failed for \(filter.rawValue): \(error)")
                counts[filter] = 0
            }
        }
        filterCounts = counts
    }

    func importAudiobooks(from urls: [URL]) {
        // Analyze first. If any detected audiobook is low-confidence about part
        // order, pause and surface a review sheet; otherwise import straight away.
        let plan = importService.analyzeImportJobs(from: urls)
        let needsReview = plan.contains { $0.summary.confidence.needsReview }

        if needsReview {
            pendingReview = ImportReviewPlan(plan: plan)
        } else {
            runImport(plan)
        }
    }

    /// User confirmed the reviewed order — proceed with the held plan.
    func confirmPendingReview() {
        guard let review = pendingReview else { return }
        pendingReview = nil
        runImport(review.plan)
    }

    /// User backed out of the review — discard the plan, import nothing.
    func cancelPendingReview() {
        pendingReview = nil
    }

    private func runImport(_ plan: [AudiobookImportService.PlannedImport]) {
        Task {
            let result = await importService.importPlan(plan)

            if result.didRejectBecauseImportInProgress {
                importSuccess = nil
                importError = result.message
                return
            }

            if result.failureCount == 0 {
                // Full success needs no alert: the new book is already visible in the library.
                importSuccess = nil
            } else if result.successCount > 0 {
                importSuccess = "Imported \(result.successCount) audiobook\(result.successCount == 1 ? "" : "s"), \(result.failureCount) failed"
            } else {
                importError = "Failed to import \(result.failureCount) audiobook\(result.failureCount == 1 ? "" : "s")"
            }

            // Refresh the library after import
            loadAudiobooks()
        }
    }
    
    func deleteAudiobook(_ audiobook: Audiobook) {
        if let currentBook = AudioManager.shared.currentAudiobook, currentBook.id == audiobook.id {
            AudioManager.shared.stop()
        }

        // Collect file paths on main thread before deleting Core Data object
        let cleanupPaths = collectCleanupPaths(audiobook)
        let title = audiobook.title ?? "Unknown"

        if let syncState = audiobook.watchSyncState {
            let onWatch = syncState.value(forKey: "onWatch") as? Bool ?? false
            if onWatch {
                WatchSyncCoordinator.shared.requestDeleteOnWatch(for: audiobook)
            }
        }

        // Release security bookmark before delete
        if let bookmarkData = audiobook.securityBookmark {
            do {
                var isStale = false
                let resolvedURL = try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)
                resolvedURL.stopAccessingSecurityScopedResource()
            } catch {
                #if DEBUG
                print("⚠️ Failed to resolve security bookmark: \(error.localizedDescription)")
                #endif
            }
        }

        viewContext.delete(audiobook)

        do {
            try viewContext.save()
            loadAudiobooks()
            #if DEBUG
            print("✅ Successfully deleted audiobook: \(title)")
            #endif

            // Clean up files on background thread after Core Data delete
            Task.detached(priority: .utility) {
                Self.cleanupFiles(at: cleanupPaths)
            }
        } catch {
            #if DEBUG
            print("❌ Failed to delete audiobook: \(error)")
            #endif
        }
    }

    private func collectCleanupPaths(_ audiobook: Audiobook) -> [URL] {
        guard let audiobookId = audiobook.id else { return [] }
        var paths: [URL] = []
        let fileManager = FileManager.default

        if let fileURL = audiobook.fileURL {
            let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let audiobooksDir = documentsURL.appendingPathComponent("Audiobooks")
            if fileURL.path.hasPrefix(audiobooksDir.path) {
                // Append the UUID subdirectory (parent of the file) so the whole directory
                // is removed, not just the file inside it.
                paths.append(fileURL.deletingLastPathComponent())
            }
        }

        if let relativePath = audiobook.value(forKey: "localMirrorRelativePath") as? String {
            let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            paths.append(documentsURL.appendingPathComponent(relativePath))
        }

        let appSupportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        paths.append(appSupportURL.appendingPathComponent("Segments").appendingPathComponent(audiobookId.uuidString))
        paths.append(appSupportURL.appendingPathComponent("Audiobooks").appendingPathComponent(audiobookId.uuidString))

        return paths
    }

    private nonisolated static func cleanupFiles(at paths: [URL]) {
        let fileManager = FileManager.default
        for url in paths {
            guard fileManager.fileExists(atPath: url.path) else { continue }
            do {
                try fileManager.removeItem(at: url)
                #if DEBUG
                print("🗑️ Deleted: \(url.lastPathComponent)")
                #endif
            } catch {
                #if DEBUG
                print("⚠️ Failed to delete \(url.lastPathComponent): \(error.localizedDescription)")
                #endif
            }
        }
    }

    private func warmArtworkCache(for audiobooks: [Audiobook]) {
        // Only warm artwork for books we haven't already cached
        let currentIDs = Set(audiobooks.map(\.objectID))
        let newIDs = currentIDs.subtracting(warmedArtworkIDs)
        guard !newIDs.isEmpty else { return }

        artworkWarmupTask?.cancel()

        let requests = audiobooks
            .filter { newIDs.contains($0.objectID) }
            .compactMap { audiobook -> ArtworkWarmupRequest? in
                guard let artwork = audiobook.artwork else { return nil }
                return ArtworkWarmupRequest(
                    key: audiobook.objectID.uriRepresentation().absoluteString,
                    data: artwork
                )
            }

        guard !requests.isEmpty else {
            warmedArtworkIDs.formUnion(newIDs)
            artworkWarmupTask = nil
            return
        }

        artworkWarmupTask = Task.detached(priority: .utility) { [weak self] in
            for request in requests {
                guard !Task.isCancelled else { return }
                _ = await ArtworkCache.shared.prepareImageAndAccentColor(for: request.key, data: request.data)
            }
            await MainActor.run {
                self?.warmedArtworkIDs.formUnion(newIDs)
            }
        }
    }
    

    private func enqueueMetadataLookupIfNeeded() {
        guard !metadataEnrichmentInProgress else { return }
        let candidates = audiobooks.filter { shouldLookupInternetMetadata(for: $0) }
        guard !candidates.isEmpty else { return }

        metadataEnrichmentInProgress = true
        #if DEBUG
        print("🌐 LIBRARY: Starting metadata enrichment for \(candidates.count) book(s)")
        #endif

        Task { [weak self] in
            guard let self = self else { return }
            defer {
                self.metadataEnrichmentInProgress = false
                #if DEBUG
                print("🌐 LIBRARY: Metadata enrichment completed")
                #endif
            }

            // Process books with limited concurrency to respect rate limiting
            let maxConcurrent = 3  // Allow 3 concurrent lookups
            await withTaskGroup(of: Void.self) { group in
                var index = 0
                for audiobook in candidates {
                    // Limit concurrency by waiting for a slot if we've reached the limit
                    if index >= maxConcurrent {
                        await group.next()  // Wait for one task to complete
                    }

                    group.addTask {
                        await self.lookupInternetMetadataOnce(for: audiobook)
                    }

                    index += 1
                }

                // Wait for remaining tasks to complete
                await group.waitForAll()
            }
        }
    }

    private func lookupInternetMetadataOnce(for audiobook: Audiobook) async {
        guard shouldLookupInternetMetadata(for: audiobook) else { return }

        let title = (audiobook.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            audiobook.metadataLookupAttempted = true
            do { try viewContext.save() } catch { logLibrary.error("Core Data save failed: \(error)") }
            return
        }

        // Log the current description value for debugging
        if let desc = audiobook.desc {
            let preview = desc.prefix(60)
            let isLowQuality = OpenLibraryMetadataService.shared.isLowQualityDescription(desc)
            #if DEBUG
            print("📝 LIBRARY: Current description for '\(title)': '\(preview)...' (low-quality: \(isLowQuality))")
            #endif
        } else {
            #if DEBUG
            print("📝 LIBRARY: Current description for '\(title)': nil")
            #endif
        }

        var shouldMarkAttempted = false
        do {
            let authorLog = audiobook.author ?? "nil"
            #if DEBUG
            print("🌐 LIBRARY: Looking up Open Library metadata for '\(title)' (author=\(authorLog))")
            #endif
            let includeDescription = isMissing(audiobook.desc)
            if let metadata = try await OpenLibraryMetadataService.shared.fetchMetadata(
                title: title,
                author: audiobook.author,
                includeDescription: includeDescription
            ) {
                applyOpenLibraryMetadata(metadata, to: audiobook)
                #if DEBUG
                print("🌐 LIBRARY: Open Library metadata applied for '\(title)'")
                #endif
                shouldMarkAttempted = true  // ✅ Success - don't retry
            } else {
                #if DEBUG
                print("🌐 LIBRARY: Open Library returned no matches for '\(title)'")
                #endif
                shouldMarkAttempted = true  // ✅ No results found - don't retry
            }
        } catch let urlError as URLError {
            // Network error - allow retry by not setting the flag
            #if DEBUG
            print("🌐 LIBRARY: Open Library network error for '\(title)': \(urlError.localizedDescription)")
            #endif
            #if DEBUG
            print("🌐 LIBRARY: Metadata lookup will retry on next library load")
            #endif
            shouldMarkAttempted = false
        } catch {
            // Other errors (parsing, etc.) - permanent failure, don't retry
            #if DEBUG
            print("🌐 LIBRARY: Open Library lookup failed for '\(title)': \(error)")
            #endif
            shouldMarkAttempted = true
        }

        audiobook.metadataLookupAttempted = shouldMarkAttempted

        do {
            try viewContext.save()
        } catch {
            #if DEBUG
            print("Failed to save metadata enrichment for '\(title)': \(error)")
            #endif
        }
    }

    private func shouldLookupInternetMetadata(for audiobook: Audiobook) -> Bool {
        guard !audiobook.metadataLookupAttempted else { return false }
        let authorMissing = isMissing(audiobook.author) || OpenLibraryMetadataService.shared.isLikelyPlaceholderAuthor(audiobook.author)
        let descriptionLowQuality = isMissing(audiobook.desc) || OpenLibraryMetadataService.shared.isLowQualityDescription(audiobook.desc)
        return isMissing(audiobook.title) || authorMissing || descriptionLowQuality
    }

    private func performMetadataLookupRetryMigrationIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: metadataRetryMigrationKey) else { return }

        let retryCandidates = audiobooks.filter { audiobook in
            guard audiobook.metadataLookupAttempted else { return false }
            let authorMissing = isMissing(audiobook.author) || OpenLibraryMetadataService.shared.isLikelyPlaceholderAuthor(audiobook.author)
            let descriptionLowQuality = isMissing(audiobook.desc) || OpenLibraryMetadataService.shared.isLowQualityDescription(audiobook.desc)
            let missingFields = authorMissing || descriptionLowQuality
            guard missingFields else { return false }
            let title = audiobook.title ?? ""
            return OpenLibraryMetadataService.shared.isLikelyTrackPrefixedTitle(title)
        }

        guard !retryCandidates.isEmpty else {
            defaults.set(true, forKey: metadataRetryMigrationKey)
            return
        }

        retryCandidates.forEach { audiobook in
            if OpenLibraryMetadataService.shared.isLikelyPlaceholderAuthor(audiobook.author) {
                audiobook.author = nil
            }
            audiobook.metadataLookupAttempted = false
        }
        do {
            try viewContext.save()
        } catch {
            #if DEBUG
            print("Failed to reset metadata lookup attempt flags: \(error)")
            #endif
        }
        defaults.set(true, forKey: metadataRetryMigrationKey)
    }

    private func isMissing(_ value: String?) -> Bool {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty ?? true
    }

    private func applyOpenLibraryMetadata(_ metadata: OpenLibraryMetadata, to audiobook: Audiobook) {
        if isMissing(audiobook.title), let fetchedTitle = cleanValue(metadata.title) {
            audiobook.title = fetchedTitle
        }
        let authorMissing = isMissing(audiobook.author) || OpenLibraryMetadataService.shared.isLikelyPlaceholderAuthor(audiobook.author)
        if authorMissing, let fetchedAuthor = cleanValue(metadata.author) {
            audiobook.author = fetchedAuthor
        }
        let descriptionLowQuality = isMissing(audiobook.desc) || OpenLibraryMetadataService.shared.isLowQualityDescription(audiobook.desc)
        if descriptionLowQuality {
            let title = audiobook.title ?? "Unknown"
            // Check if Open Library has a description to offer
            if let fetchedDescription = cleanValue(metadata.description) {
                // Open Library has a description - replace the low-quality one
                if let oldDesc = audiobook.desc, !oldDesc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let preview = oldDesc.prefix(40)
                    #if DEBUG
                    print("🌐 LIBRARY: Replaced low-quality description '\(preview)...' for '\(title)'")
                    #endif
                } else {
                    #if DEBUG
                    print("🌐 LIBRARY: Added Open Library description for '\(title)' (was missing/empty)")
                    #endif
                }
                audiobook.desc = fetchedDescription
            } else {
                // Open Library has no description - keep what we have (better than nothing)
                if let oldDesc = audiobook.desc, !oldDesc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let preview = oldDesc.prefix(40)
                    #if DEBUG
                    print("⚠️ LIBRARY: Open Library has no description for '\(title)' - keeping low-quality: '\(preview)...'")
                    #endif
                } else {
                    #if DEBUG
                    print("⚠️ LIBRARY: Open Library has no description for '\(title)' - description remains empty")
                    #endif
                }
            }
        }
    }

    private func cleanValue(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == true ? nil : trimmed
    }

    static let supportedTypes: [UTType] = {
        var types: [UTType] = [.audio, .mp3, .mpeg4Audio, .wav, .aiff]
        let additionalTypes = ["com.apple.coreaudio-format", "com.apple.m4a-audio", "com.audible.aa-audio", "com.audible.aax-audio", "public.mp4", "org.xiph.flac", "org.xiph.ogg-audio", "public.aac-audio"]
        for typeIdentifier in additionalTypes {
            if let utType = UTType(typeIdentifier) {
                types.append(utType)
            }
        }
        return types
    }()
}

private struct ArtworkWarmupRequest: Sendable {
    let key: String
    let data: Data
}

/// Related book metadata is captured on change, never while SwiftUI draws a row.
@MainActor
final class AudiobookCatalogViewModel: ObservableObject {
    /// One chapter row for the wide-layout book detail.
    struct ChapterSummary: Equatable, Identifiable {
        let id: Int
        let title: String
        let startTime: TimeInterval
        let duration: TimeInterval
    }

    struct Snapshot: Equatable {
        var isFromStoryteller = false
        var chapterCount = 0
        var bookmarkCount = 0
        var syncState = "idle"
        var syncProgress = 0.0
        var onWatch = false
        var shouldSync = false
        var syncDetail: String?
        var syncIcon = "applewatch"
        var errorMessage: String?
        var errorCode = 0
        var isRetryable = false
    }
    @Published private(set) var snapshot = Snapshot()
    /// Chapter rows for the wide-layout detail; loaded only when asked for.
    @Published private(set) var chapters: [ChapterSummary] = []
    private var chapterTask: Task<Void, Never>?
    private var changes: AnyCancellable?
    private weak var audiobook: Audiobook?
    private var relatedIDs: Set<NSManagedObjectID> = []
    private var includesDetailCounts = false
    private var includesChapters = false

    func observe(_ audiobook: Audiobook, includeDetailCounts: Bool = false, includeChapters: Bool = false) {
        self.audiobook = audiobook
        includesDetailCounts = includeDetailCounts || includeChapters
        includesChapters = includeChapters
        if includeChapters { loadChapters(for: audiobook) }
        refresh()
        changes = NotificationCenter.default.publisher(
            for: .NSManagedObjectContextObjectsDidChange, object: audiobook.managedObjectContext
        )
        .filter { [weak self] in self?.isRelevant($0) == true }
        .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
        .sink { [weak self] _ in self?.refresh() }
    }

    private func isRelevant(_ notification: Notification) -> Bool {
        guard let audiobook else { return false }
        let changes = notification.userInfo ?? [:]
        if changes[NSInvalidatedAllObjectsKey] != nil { return true }
        let keys = [NSInsertedObjectsKey, NSDeletedObjectsKey, NSUpdatedObjectsKey,
                    NSRefreshedObjectsKey, NSInvalidatedObjectsKey]
        for key in keys {
            let objects = changes[key] as? Set<NSManagedObject> ?? []
            for object in objects {
                if relatedIDs.contains(object.objectID) { return true }
                guard object.objectID == audiobook.objectID else { continue }
                if key != NSUpdatedObjectsKey { return true }
                let changed = Set(object.changedValuesForCurrentEvent().keys)
                let metadata: Set<String> = ["externalLink", "watchSyncState", "shouldSyncToWatch", "chapters", "bookmarks"]
                if changed.isEmpty || !changed.isDisjoint(with: metadata) { return true }
            }
        }
        return false
    }

    private func refresh() {
        guard let audiobook, !audiobook.isDeleted else { return }
        let sync = audiobook.syncState
        relatedIDs = Set([sync?.objectID, audiobook.externalLink?.objectID].compactMap { $0 })
        if includesDetailCounts {
            relatedIDs.formUnion((audiobook.chapters?.allObjects as? [NSManagedObject] ?? []).map(\.objectID))
            relatedIDs.formUnion((audiobook.bookmarks?.allObjects as? [NSManagedObject] ?? []).map(\.objectID))
        }
        let next = Snapshot(
            isFromStoryteller: audiobook.isFromStoryteller,
            chapterCount: includesDetailCounts ? (audiobook.chapters?.count ?? 0) : 0,
            bookmarkCount: includesDetailCounts ? (audiobook.bookmarks?.count ?? 0) : 0,
            syncState: sync?.state?.lowercased() ?? "idle",
            syncProgress: sync?.progress ?? 0,
            onWatch: sync?.onWatch ?? false,
            shouldSync: audiobook.shouldSyncToWatch,
            syncDetail: sync?.detailedDisplayState,
            syncIcon: sync?.iconName ?? "applewatch",
            errorMessage: sync?.lastError,
            errorCode: Int(sync?.lastErrorCode ?? 0),
            isRetryable: sync?.isSyncErrorRetryable ?? false
        )
        if snapshot != next { snapshot = next }
    }

    /// Same sources the player uses: chapters stored at import, else each file's chapter
    /// metadata (read off the main thread and cached by AudioManager). Synthetic 30-minute
    /// segments are left out; a book without chapters shows none.
    private func loadChapters(for audiobook: Audiobook) {
        chapterTask?.cancel()
        let duration = audiobook.duration
        let stored = audiobook.storedChapters
        if !stored.isEmpty {
            let parts = [PlaybackSectionTimeline.Part(
                start: 0, duration: duration,
                markers: stored.map { PlaybackSectionTimeline.Marker(time: $0.startTime, title: $0.title) }
            )]
            chapters = Self.summaries(PlaybackSectionTimeline.build(duration: duration, parts: parts))
            return
        }
        let sourceParts = audiobook.sortedSourceParts
        let sources: [(url: URL?, start: Double, duration: Double)] = sourceParts.isEmpty
            ? [(Self.localFileURL(for: audiobook), 0, duration)]
            : sourceParts.map { part in
                let resolved = part.fileRelativePath.map { StorageService.shared.resolve(relativePath: $0) }
                let url = resolved.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? part.fileURL
                return (url, part.startTime, part.duration)
            }
        chapterTask = Task { [weak self] in
            var parts: [PlaybackSectionTimeline.Part] = []
            for source in sources {
                guard !Task.isCancelled else { return }
                var markers: [PlaybackSectionTimeline.Marker] = []
                if let url = source.url, url.isFileURL {
                    let found: [AudioManager.ChapterInfo] = await AudioManager.shared.loadChapters(for: url)
                    markers = found.map { PlaybackSectionTimeline.Marker(time: $0.time, title: $0.title) }
                }
                parts.append(PlaybackSectionTimeline.Part(start: source.start, duration: source.duration, markers: markers))
            }
            guard !Task.isCancelled else { return }
            self?.chapters = Self.summaries(PlaybackSectionTimeline.build(duration: duration, parts: parts))
        }
    }

    /// A readable local copy of a single-file book, without opening security scope:
    /// the local mirror, the stored URL, or the import folder after a container move.
    private static func localFileURL(for audiobook: Audiobook) -> URL? {
        let fileManager = FileManager.default
        if let relative = audiobook.value(forKey: "localMirrorRelativePath") as? String, !relative.isEmpty {
            let mirror = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(relative)
            if fileManager.fileExists(atPath: mirror.path) { return mirror }
        }
        guard let stored = audiobook.fileURL else { return nil }
        if fileManager.fileExists(atPath: stored.path) { return stored }
        // The app container's path changes across reinstalls; keep the part below Documents.
        guard let range = stored.path.range(of: "/Documents/") else { return nil }
        let rebased = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(String(stored.path[range.upperBound...]))
        return fileManager.fileExists(atPath: rebased.path) ? rebased : nil
    }

    private static func summaries(_ sections: [PlaybackSection]) -> [ChapterSummary] {
        sections.filter { $0.kind == .chapter }.enumerated().map { index, section in
            ChapterSummary(id: index, title: section.title, startTime: section.start,
                           duration: max(0, section.end - section.start))
        }
    }
}
