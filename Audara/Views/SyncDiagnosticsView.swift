import SwiftUI
import WatchConnectivity
import Combine
import CoreData
import Foundation
import UIKit

struct SyncDiagnosticsView: View {
    private static let activeTransferStates: Set<String> = ["queued", "transferring", "awaitingConfirmation"]

    struct ExportItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    @State private var refreshTick: Int = 0
    @State private var syncingBooks: [AudiobookRow] = []
    @State private var confirmDeleteAll: Bool = false
    @State private var audioFiles: [FileInfo] = []
    @State private var isLoadingFiles = false
    @State private var confirmCleanupStrayFiles: Bool = false
    @State private var isCleaningStrayFiles = false
    @State private var cleanupResults: CleanupResults? = nil
    @State private var showingTransferQueue = false
    @State private var isLogCaptureEnabled = DiagnosticLogStore.shared.isCaptureEnabled
    @State private var logStatusMessage: String? = nil
    @State private var exportItem: ExportItem? = nil
    @State private var isRequestingWatchLog = false
    @StateObject private var watchStatus = WatchSyncStatusViewModel()

    private var session: WCSession? { WCSession.isSupported() ? WCSession.default : nil }

    private var outstandingFileTransfers: [WCSessionFileTransfer] {
        session?.outstandingFileTransfers ?? []
    }

    private var outstandingUserInfos: Int {
        session?.outstandingUserInfoTransfers.count ?? 0
    }

    let ticker = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        List {
            connectionSection
            volumeDiagnosticsSection
            activeTransfersSection
            logSection
            RemoteLogSettingsSection()
            maintenanceSection
        }
        .onReceive(ticker) { _ in
            refreshTick &+= 1
            refreshSyncingBooks()
            watchStatus.refresh(includeInventory: refreshTick % 3 == 0)
        }
        .onAppear {
            refreshSyncingBooks()
            refreshAudioFiles()
            refreshLogState()
            watchStatus.refresh(includeInventory: true)
            // Best-effort refresh so the Watch buffer shown here is current.
            // Silently skipped if the Watch is unreachable or capture is off.
            WatchDiagnosticLogPoller.shared.handleDiagnosticsScreenAppeared()
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
        .sheet(isPresented: $showingTransferQueue) {
            TransferQueueView()
        }
        .sheet(item: $exportItem) { item in
            ActivityView(activityItems: [item.url])
        }
        .alert("Delete all data?", isPresented: $confirmDeleteAll) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { deleteAllData() }
        } message: {
            Text("This will remove all audiobooks, segments, bookmarks, and sync state from this iPhone. This action cannot be undone.")
        }
        .alert("Clean up stray files?", isPresented: $confirmCleanupStrayFiles) {
            Button("Cancel", role: .cancel) {}
            Button("Clean Up") { cleanupStrayFiles() }
        } message: {
            Text("This will scan for audio files that don't belong to any audiobooks in your library and delete them to free up storage space.")
        }
        .alert("Cleanup Complete", isPresented: Binding(get: { cleanupResults != nil }, set: { if !$0 { cleanupResults = nil } })) {
            Button("OK") { cleanupResults = nil }
        } message: {
            if let results = cleanupResults {
                if results.deletedFilesCount > 0 {
                    Text("Deleted \(results.deletedFilesCount) stray files and freed \(ByteCountFormatter.string(fromByteCount: results.totalSizeFreed, countStyle: .file)) of storage." + (results.errors.isEmpty ? "" : "\n\nSome files could not be deleted."))
                } else {
                    Text("No stray files found. Your storage is already clean!")
                }
            }
        }
    }

    private var connectionSection: some View {
        Section(header: Text("Connection").foregroundColor(MartianTheme.textSecondary)) {
            sessionRow(label: "Connection", value: watchStatus.connectionStatusDescription)
            sessionRow(label: "Activation", value: watchStatus.activationStateDescription)
            sessionRow(label: "Paired", value: watchStatus.isPaired ? "Yes" : "No")
            sessionRow(label: "Watch App", value: watchStatus.isWatchAppInstalled ? "Installed" : "Not installed")
            sessionRow(label: "Pending Content", value: watchStatus.hasPendingContent ? "Yes" : "No")
            sessionRow(label: "Watch Storage", value: watchStatus.watchStorageDescription)
        }
    }

    private var activeTransfersSection: some View {
        Section(header: Text("Active Transfers").foregroundColor(MartianTheme.textSecondary)) {
            Button {
                showingTransferQueue = true
            } label: {
                HStack {
                    Text("Transfer Queue")
                    Spacer()
                    Text("\(outstandingFileTransfers.count)")
                        .foregroundColor(MartianTheme.textSecondary)
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(MartianTheme.textSecondary)
                }
            }
            .buttonStyle(.plain)
            .martianListRow()

            sessionRow(label: "Queued User Updates", value: "\(outstandingUserInfos)")
            sessionRow(label: "Sync Summary", value: watchStatus.syncStatusDescription)
            watchInventoryRow

            if !syncingBooks.isEmpty {
                ForEach(syncingBooks) { book in
                    syncingBookRow(book)
                }
            } else {
                Text("No active audiobook syncs")
                    .font(.caption)
                    .foregroundColor(MartianTheme.textSecondary)
                    .martianListRow()
            }
        }
    }

    private var volumeDiagnosticsSection: some View {
        Section(header: Text("Volume").foregroundColor(MartianTheme.textSecondary)) {
            sessionRow(label: "Effective Volume", value: AudioManager.shared.diagnosticEffectiveVolume)
            sessionRow(label: "System Volume", value: AudioManager.shared.diagnosticSystemVolume)
            sessionRow(label: "Player Volume", value: AudioManager.shared.diagnosticPlayerVolume)
        }
    }

    private var watchInventoryRow: some View {
        HStack {
            if watchStatus.isRefreshingInventory {
                ProgressView()
                    .scaleEffect(0.8)
                    .frame(width: 16, height: 16)
            } else {
                Image(systemName: "applewatch")
                    .foregroundColor(MartianTheme.textSecondary)
            }
            Text("Watch Files")
            Spacer()
            if let inventory = watchStatus.watchInventory {
                Text("\(inventory.totalSegments) segments")
                    .foregroundColor(MartianTheme.textSecondary)
            } else {
                Text("--")
                    .foregroundColor(MartianTheme.textSecondary)
            }
        }
        .onTapGesture {
            watchStatus.requestWatchInventory()
        }
        .martianListRow()
    }

    private func syncingBookRow(_ book: AudiobookRow) -> some View {
        let progressText = String(format: "%.0f%%", book.progress * 100)
        return NavigationLink(destination: AudiobookSegmentSyncView(audiobookId: book.id)) {
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title)
                    .lineLimit(1)
                    .font(.callout)

                HStack {
                    Text("iPhone confirmed:")
                        .font(.caption2)
                        .foregroundColor(MartianTheme.textSecondary)
                    Spacer()
                    Text("\(book.completed)/\(book.total)")
                        .font(.caption)
                        .foregroundColor(MartianTheme.textSecondary)
                }

                if let inventory = watchStatus.watchInventory,
                   let bookInventory = inventory.bookSegmentCounts[book.id] {
                    HStack {
                        Text("Watch physical:")
                            .font(.caption2)
                            .foregroundColor(MartianTheme.textSecondary)
                        Spacer()
                        Text("\(bookInventory)/\(book.total)")
                            .font(.caption)
                            .foregroundColor(bookInventory == book.completed ? MartianTheme.textSecondary : MartianTheme.statusWarning)
                    }
                } else {
                    HStack {
                        Text("Watch physical:")
                            .font(.caption2)
                            .foregroundColor(MartianTheme.textSecondary)
                        Spacer()
                        Text("--")
                            .font(.caption)
                            .foregroundColor(MartianTheme.textSecondary)
                    }
                }

                Text("Progress: \(progressText)")
                    .font(.caption2)
                    .foregroundColor(MartianTheme.textSecondary)
            }
            .padding(.vertical, 2)
        }
        .martianListRow()
    }

    private var maintenanceSection: some View {
        Section(header: Text("Maintenance").foregroundColor(MartianTheme.textSecondary)) {
            Button("Reconcile Sync State") {
                WatchSyncCoordinator.shared.reconcileState(isManual: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    watchStatus.requestWatchInventory()
                }
            }
            .martianListRow()
            Button("Refresh Watch Inventory") { watchStatus.requestWatchInventory() }
                .martianListRow()
            NavigationLink(
                destination: AudioFilesView(
                    audioFiles: audioFiles,
                    isLoadingFiles: isLoadingFiles,
                    onDelete: deleteAudioFiles
                )
            ) {
                HStack {
                    Text("Files")
                    Spacer()
                    if isLoadingFiles {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else {
                        Text("\(audioFiles.count)")
                            .foregroundColor(MartianTheme.textSecondary)
                    }
                }
            }
            .martianListRow()
            Button("Clear Queue", role: .destructive) { clearQueue() }
                .martianListRow()
            HStack {
                if isCleaningStrayFiles {
                    ProgressView()
                        .scaleEffect(0.8)
                        .padding(.trailing, 4)
                }
                Text(isCleaningStrayFiles ? "Cleaning..." : "Clean Up Stray Files")
            }
            .onTapGesture {
                if !isCleaningStrayFiles {
                    confirmCleanupStrayFiles = true
                }
            }
            .foregroundColor(isCleaningStrayFiles ? MartianTheme.textSecondary : MartianTheme.textPrimary)
            .martianListRow()
            Button("Delete All Data", role: .destructive) { confirmDeleteAll = true }
                .martianListRow()
        }
    }

    private var logSection: some View {
        Section(header: Text("Diagnostic Log").foregroundColor(MartianTheme.textSecondary)) {
            Toggle("Capture Log", isOn: Binding(
                get: { isLogCaptureEnabled },
                set: { newValue in
                    isLogCaptureEnabled = newValue
                    DiagnosticLogStore.shared.setCaptureEnabled(newValue)
                    refreshLogState(message: newValue ? "iPhone diagnostic capture enabled" : "iPhone diagnostic capture disabled")
                }
            ))
            .martianListRow()

            sessionRow(label: "iPhone Buffer", value: localLogSummaryText())
            sessionRow(label: "Watch Buffer", value: watchLogSummaryText())
            sessionRow(label: "Watch Last Synced", value: watchLastSyncedText())

            Button {
                requestWatchLogSnapshot()
            } label: {
                HStack {
                    if isRequestingWatchLog {
                        ProgressView()
                            .scaleEffect(0.8)
                            .padding(.trailing, 4)
                    }
                    Text(isRequestingWatchLog ? "Fetching Watch Log..." : "Fetch Watch Log Now")
                }
            }
            .disabled(isRequestingWatchLog)
            .martianListRow()

            Button("Export iPhone Log") {
                exportLog(scope: .iPhone, label: "iPhone")
            }
            .martianListRow()

            Button("Export Watch Log") {
                exportLog(scope: .watch, label: "Watch")
            }
            .disabled(DiagnosticLogStore.shared.companionSummary().lineCount == 0)
            .martianListRow()

            Button("Export Combined Log") {
                exportLog(scope: .combined, label: "combined")
            }
            .martianListRow()

            Button("Clear iPhone Log", role: .destructive) {
                DiagnosticLogStore.shared.clearLocal()
                refreshLogState(message: "Cleared iPhone diagnostic log")
            }
            .martianListRow()

            if DiagnosticLogStore.shared.companionSummary().lineCount > 0 {
                Button("Clear Watch Log", role: .destructive) {
                    DiagnosticLogStore.shared.clearCompanion()
                    refreshLogState(message: "Cleared saved Watch log")
                }
                .martianListRow()
            }

            if let logStatusMessage {
                Text(logStatusMessage)
                    .font(.caption2)
                    .foregroundColor(MartianTheme.textSecondary)
                    .martianListRow()
            }
        }
    }

    private func sessionRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .foregroundColor(MartianTheme.textPrimary)
            Spacer()
            Text(value)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .martianListRow()
    }

    private func refreshLogState(message: String? = nil) {
        isLogCaptureEnabled = DiagnosticLogStore.shared.isCaptureEnabled
        logStatusMessage = message
    }

    private func localLogSummaryText() -> String {
        let summary = DiagnosticLogStore.shared.localSummary()
        return summary.lineCount == 0
            ? (summary.isEnabled ? "armed" : "off")
            : "\(summary.lineCount) lines"
    }

    private func watchLogSummaryText() -> String {
        let summary = DiagnosticLogStore.shared.companionSummary()
        guard summary.lineCount > 0 else { return "--" }
        return "\(summary.lineCount) lines"
    }

    private func watchLastSyncedText() -> String {
        guard let updatedAt = DiagnosticLogStore.shared.companionSummary().updatedAt else {
            return "never"
        }
        let elapsed = Date().timeIntervalSince(updatedAt)
        if elapsed < 60 { return "just now" }
        if elapsed < 3600 { return "\(Int(elapsed / 60))m ago" }
        return "\(Int(elapsed / 3600))h ago"
    }

    private func exportLog(scope: DiagnosticLogStore.ExportScope, label: String) {
        do {
            let url = try DiagnosticLogStore.shared.prepareExportFile(scope: scope)
            exportItem = ExportItem(url: url)
            refreshLogState(message: "Prepared \(label) log export")
        } catch {
            refreshLogState(message: "Failed to prepare \(label) log export: \(error.localizedDescription)")
        }
    }

    private func requestWatchLogSnapshot() {
        isRequestingWatchLog = true
        WatchDiagnosticLogPoller.shared.requestSnapshotNow { status in
            isRequestingWatchLog = false
            refreshLogState(message: status)
        }
    }

    private func clearQueue() {
        WatchSyncCoordinator.shared.clearQueue()
        refreshSyncingBooks()
        refreshAudioFiles()
        watchStatus.refresh(includeInventory: true)
    }

    private func deleteAllData() {
        // Stop/cancel any active transfers first
        WatchSyncCoordinator.shared.clearQueue()
        // Remove all Core Data entities and local sync artifacts
        PersistenceController.shared.deleteAllData()
        // Refresh UI lists
        syncingBooks = []
        audioFiles = []
        watchStatus.refresh(includeInventory: true)
    }

    // MARK: - File Management
    struct FileInfo: Identifiable, Hashable {
        let id = UUID()
        let url: URL
        let name: String
        let size: Int64
        let modificationDate: Date
        let segmentStartTime: TimeInterval?
        let segmentDuration: TimeInterval?
        let audiobookId: UUID?
        let segmentIndex: Int?
    }

    struct CleanupResults {
        let deletedFilesCount: Int
        let totalSizeFreed: Int64
        let errors: [String]
    }

    private struct SegmentMetadata {
        let startTime: TimeInterval
        let duration: TimeInterval
        let audiobookId: UUID
        let segmentIndex: Int
    }

    private func refreshAudioFiles() {
        isLoadingFiles = true
        Task {
            let foundFiles = await loadAudioFileSnapshot()
            await MainActor.run {
                self.audioFiles = foundFiles
                self.isLoadingFiles = false
            }
        }
    }

    private func deleteAudioFiles(at offsets: IndexSet) {
        let filesToDelete = offsets.map { audioFiles[$0] }

        // Direct file removal — coordinator integration handled at call site
        for file in filesToDelete {
            try? FileManager.default.removeItem(at: file.url)
        }

        audioFiles.remove(atOffsets: offsets)
    }

    private func cleanupStrayFiles() {
        isCleaningStrayFiles = true

        Task {
            let results = await performStrayFileCleanup()
            await MainActor.run {
                self.isCleaningStrayFiles = false
                self.cleanupResults = results
                self.refreshAudioFiles()
            }
        }
    }

    private func performStrayFileCleanup() async -> CleanupResults {
        var deletedFilesCount = 0
        var totalSizeFreed: Int64 = 0
        var errors: [String] = []

        do {
            let validAudiobookIds = try await PersistenceController.shared.performBackgroundTask(name: "diagnostics-valid-audiobook-ids") { context in
                let fetchRequest = NSFetchRequest<Audiobook>(entityName: "Audiobook")
                fetchRequest.propertiesToFetch = ["id"]
                fetchRequest.includesPropertyValues = false
                return Set(try context.fetch(fetchRequest).compactMap(\.id))
            }

            #if DEBUG
            print("📋 Found \(validAudiobookIds.count) valid audiobooks in Core Data: \(validAudiobookIds.map { $0.uuidString.prefix(8) })")
            #endif

            // Step 2: Scan directories for audio files with recursive enumeration
            let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

            let rootDirectoriesToScan = [
                appSupportURL.appendingPathComponent("Segments"),
                appSupportURL.appendingPathComponent("Audiobooks"),
                documentsURL
            ]

            for rootDirectory in rootDirectoriesToScan {
                guard FileManager.default.fileExists(atPath: rootDirectory.path) else {
                    #if DEBUG
                    print("🔍 Directory does not exist: \(rootDirectory.lastPathComponent)")
                    #endif
                    continue
                }

                #if DEBUG
                print("🔍 Scanning directory: \(rootDirectory.path)")
                #endif

                // Use recursive enumeration to find all .m4a files
                guard let enumerator = FileManager.default.enumerator(
                    at: rootDirectory,
                    includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else {
                    errors.append("Failed to create enumerator for \(rootDirectory.lastPathComponent)")
                    continue
                }

                let cleanupAudioExtensions: Set<String> = ["m4a", "mp3", "m4b", "aac", "wav"]
                var foundFilesCount = 0
                let files = enumerator.allObjects.compactMap { $0 as? URL }
                for fileURL in files {
                    guard cleanupAudioExtensions.contains(fileURL.pathExtension.lowercased()) else { continue }
                    foundFilesCount += 1

                    let filename = fileURL.deletingPathExtension().lastPathComponent
                    let parentDirectoryName = fileURL.deletingLastPathComponent().lastPathComponent
                    var isStrayFile = false
                    // Determine file type and extract audiobook ID
                    if filename.hasPrefix("seg_") {
                        // iPhone pattern: seg_{index}.m4a in Application Support/Segments/{audiobookId}/
                        // Extract audiobook ID from parent directory
                        if let parentId = UUID(uuidString: parentDirectoryName) {
                            isStrayFile = !validAudiobookIds.contains(parentId)
                            #if DEBUG
                            print("📁 iPhone segment file: \(filename) in \(parentDirectoryName) -> valid: \(!isStrayFile)")
                            #endif
                        } else {
                            isStrayFile = true // Parent directory is not a valid UUID
                            #if DEBUG
                            print("❌ Invalid parent directory for iPhone segment: \(filename) in \(parentDirectoryName)")
                            #endif
                        }
                    } else if filename.contains("_segment_") {
                        // Watch pattern: {audiobookId}_segment_{index}.m4a
                        if let range = filename.range(of: "_segment_") {
                            let idString = String(filename[..<range.lowerBound])
                            if let bookId = UUID(uuidString: idString) {
                                isStrayFile = !validAudiobookIds.contains(bookId)
                                #if DEBUG
                                print("⌚ Watch segment file: \(filename) -> valid: \(!isStrayFile)")
                                #endif
                            } else {
                                isStrayFile = true // Invalid UUID format
                                #if DEBUG
                                print("❌ Invalid UUID in Watch segment filename: \(filename)")
                                #endif
                            }
                        } else {
                            isStrayFile = true // Malformed segment filename
                            #if DEBUG
                            print("❌ Malformed Watch segment filename: \(filename)")
                            #endif
                        }
                    } else if let bookId = UUID(uuidString: filename) {
                        // Monolithic file: {audiobookId}.m4a
                        isStrayFile = !validAudiobookIds.contains(bookId)
                        #if DEBUG
                        print("📄 Monolithic file: \(filename) -> valid: \(!isStrayFile)")
                        #endif
                    } else {
                        // Unknown pattern
                        isStrayFile = true
                        #if DEBUG
                        print("❓ Unknown file pattern: \(filename)")
                        #endif
                    }

                    if isStrayFile {
                        do {
                            let resourceValues = try fileURL.resourceValues(forKeys: [.fileSizeKey])
                            let fileSize = Int64(resourceValues.fileSize ?? 0)

                            try FileManager.default.removeItem(at: fileURL)
                            deletedFilesCount += 1
                            totalSizeFreed += fileSize
                            #if DEBUG
                            print("🗑️ Deleted stray file: \(fileURL.path) (\(ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)))")
                            #endif
                        } catch {
                            errors.append("Failed to delete \(fileURL.lastPathComponent): \(error.localizedDescription)")
                            #if DEBUG
                            print("❌ Failed to delete: \(fileURL.path) - \(error.localizedDescription)")
                            #endif
                        }
                    }
                }

                #if DEBUG
                print("📊 Found \(foundFilesCount) audio files in \(rootDirectory.lastPathComponent)")
                #endif
            }
        } catch {
            errors.append("Failed to fetch audiobooks: \(error.localizedDescription)")
            return CleanupResults(deletedFilesCount: 0, totalSizeFreed: 0, errors: errors)
        }

        #if DEBUG
        print("🧹 Cleanup complete: \(deletedFilesCount) files deleted, \(ByteCountFormatter.string(fromByteCount: totalSizeFreed, countStyle: .file)) freed")
        #endif
        return CleanupResults(deletedFilesCount: deletedFilesCount, totalSizeFreed: totalSizeFreed, errors: errors)
    }

    private func loadAudioFileSnapshot() async -> [FileInfo] {
        let segmentLookup: [String: SegmentMetadata]
        do {
            segmentLookup = try await PersistenceController.shared.performBackgroundTask(name: "diagnostics-audio-files") { context in
                let fetchRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
                fetchRequest.relationshipKeyPathsForPrefetching = ["audiobook"]
                let segments = try context.fetch(fetchRequest)

                var lookup: [String: SegmentMetadata] = [:]
                for segment in segments {
                    guard let audiobook = segment.value(forKey: "audiobook") as? NSManagedObject,
                          let audiobookId = audiobook.value(forKey: "id") as? UUID else { continue }
                    let segmentIndex = Int((segment.value(forKey: "segmentIndex") as? Int32) ?? 0)
                    let metadata = SegmentMetadata(
                        startTime: (segment.value(forKey: "startTime") as? Double) ?? 0.0,
                        duration: (segment.value(forKey: "duration") as? Double) ?? 0.0,
                        audiobookId: audiobookId,
                        segmentIndex: segmentIndex
                    )
                    lookup["\(audiobookId.uuidString)/seg_\(segmentIndex).m4a"] = metadata
                    lookup["\(audiobookId.uuidString)_segment_\(segmentIndex).m4a"] = metadata
                }
                return lookup
            }
        } catch {
            #if DEBUG
            print("❌ Failed to fetch segments: \(error)")
            #endif
            return []
        }

        let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let segmentsURL = appSupportURL.appendingPathComponent("Segments")
        let audioExtensions: Set<String> = ["m4a", "mp3", "m4b", "aac", "wav"]
        var foundFiles: [FileInfo] = []

        if let enumerator = FileManager.default.enumerator(
            at: segmentsURL,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: .skipsHiddenFiles
        ) {
            let files = enumerator.allObjects.compactMap { $0 as? URL }
            for fileURL in files where audioExtensions.contains(fileURL.pathExtension.lowercased()) {
                guard let resources = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                      let size = resources.fileSize,
                      let date = resources.contentModificationDate else { continue }

                let filename = fileURL.deletingPathExtension().lastPathComponent
                let parentDirectoryName = fileURL.deletingLastPathComponent().lastPathComponent

                let metadata: SegmentMetadata?
                if filename.hasPrefix("seg_") {
                    metadata = segmentLookup["\(parentDirectoryName)/\(fileURL.lastPathComponent)"]
                } else if filename.contains("_segment_") {
                    metadata = segmentLookup[fileURL.lastPathComponent]
                } else {
                    metadata = nil
                }

                foundFiles.append(FileInfo(
                    url: fileURL,
                    name: fileURL.lastPathComponent,
                    size: Int64(size),
                    modificationDate: date,
                    segmentStartTime: metadata?.startTime,
                    segmentDuration: metadata?.duration,
                    audiobookId: metadata?.audiobookId,
                    segmentIndex: metadata?.segmentIndex
                ))
            }
        }

        foundFiles.sort { file1, file2 in
            if let id1 = file1.audiobookId, let id2 = file2.audiobookId, id1 != id2 {
                return id1.uuidString < id2.uuidString
            }
            if let idx1 = file1.segmentIndex, let idx2 = file2.segmentIndex {
                return idx1 < idx2
            }
            return file1.modificationDate > file2.modificationDate
        }

        return foundFiles
    }

    // MARK: - Local helpers
    struct AudiobookRow: Identifiable {
        let id: UUID
        let title: String
        let progress: Double
        let completed: Int
        let total: Int
    }

    private func refreshSyncingBooks() {
        let ctx = PersistenceController.shared.viewContext
        let request = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        request.fetchBatchSize = 20
        request.includesPropertyValues = true
        do {
            let books = try ctx.fetch(request)
            var rows: [AudiobookRow] = []
            for book in books {
                let segs = (book.segments as? Set<NSManagedObject>) ?? []
                if segs.isEmpty { continue }
                var total = 0
                var completed = 0
                var sumProgress = 0.0
                var hasActive = false
                for s in segs {
                    total += 1
                    if let ss = s.value(forKey: "watchSyncState") as? NSManagedObject {
                        let state = (ss.value(forKey: "state") as? String) ?? "pending"
                        let prog = (ss.value(forKey: "progress") as? Double) ?? 0.0
                        sumProgress += prog
                        if state == "completed" { completed += 1 }
                        // Treat only actively queued/transferring segments as part of the queue display
                        if Self.activeTransferStates.contains(state) {
                            hasActive = true
                        }
                    }
                }
                guard hasActive else { continue }
                let avg = total > 0 ? sumProgress / Double(total) : 0.0
                rows.append(AudiobookRow(id: book.id ?? UUID(), title: book.title ?? "Unknown", progress: avg, completed: completed, total: total))
            }
            // Stable order by progress ascending
            syncingBooks = rows.sorted { $0.progress < $1.progress }
        } catch {
            syncingBooks = []
        }
    }
}

// MARK: - Transfer Queue Detail
struct TransferQueueView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var refreshTick: Int = 0

    private let ticker = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    private var transfers: [WCSessionFileTransfer] {
        guard WCSession.isSupported() else { return [] }
        return WCSession.default.outstandingFileTransfers
    }

    var body: some View {
        NavigationView {
            List {
                if transfers.isEmpty {
                    Text("No outstanding file transfers")
                        .foregroundColor(MartianTheme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 20)
                        .martianListRow()
                } else {
                    Section(header: Text("Outstanding Transfers (\(transfers.count))").foregroundColor(MartianTheme.textSecondary)) {
                        ForEach(transfers, id: \.file.fileURL) { transfer in
                            VStack(alignment: .leading, spacing: 4) {
                                Text({
                                    let meta = transfer.file.metadata ?? [:]
                                    let episodeTitle = meta["title"] as? String
                                    let podcastTitle = meta["podcastTitle"] as? String
                                    if let podcast = podcastTitle, let episode = episodeTitle {
                                        return "\(podcast) - \(episode)"
                                    } else if let title = episodeTitle ?? podcastTitle {
                                        return title
                                    } else {
                                        return transfer.file.fileURL.lastPathComponent
                                    }
                                }())
                                    .lineLimit(2)
                                Text(String(format: "%.0f%% complete", transfer.progress.fractionCompleted * 100))
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundColor(MartianTheme.textSecondary)
                            }
                            .padding(.vertical, 2)
                            .martianListRow()
                        }
                    }
                }
            }
            .navigationTitle("Transfer Queue")
            .navigationBarTitleDisplayMode(.inline)
            .martianListStyle()
            .onReceive(ticker) { _ in
                refreshTick &+= 1
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .id(refreshTick)
    }
}

// MARK: - Audio Files Detail View
struct AudioFilesView: View {
    let audioFiles: [SyncDiagnosticsView.FileInfo]
    let isLoadingFiles: Bool
    let onDelete: (IndexSet) -> Void

    var body: some View {
        List {
            if isLoadingFiles {
                HStack {
                    ProgressView()
                    Text("Scanning for audio files...")
                        .padding(.leading, 8)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 20)
                .martianListRow()
            } else if audioFiles.isEmpty {
                Text("No local audio files found")
                    .foregroundColor(MartianTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
                    .martianListRow()
            } else {
                Section(header: Text("Audiobook Files (\(audioFiles.count))").foregroundColor(MartianTheme.textSecondary)) {
                    ForEach(audioFiles) { file in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(file.name)
                                .lineLimit(2)
                                .font(.callout)
                            HStack {
                                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                    .font(.caption)
                                    .foregroundColor(MartianTheme.textSecondary)
                                Spacer()
                                if let startTime = file.segmentStartTime {
                                    Text(formatTime(startTime))
                                        .font(.caption)
                                        .foregroundColor(MartianTheme.textSecondary)
                                } else {
                                    Text("--:--")
                                        .font(.caption)
                                        .foregroundColor(MartianTheme.textSecondary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        .martianListRow()
                    }
                    .onDelete(perform: onDelete)
                }
            }
        }
        .navigationTitle("Files")
        .navigationBarTitleDisplayMode(.large)
        .martianListStyle()
    }

    private func formatTime(_ timeInterval: TimeInterval) -> String {
        let hours = Int(timeInterval) / 3600
        let minutes = Int(timeInterval) % 3600 / 60
        let seconds = Int(timeInterval) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
