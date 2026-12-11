import SwiftUI
import WatchConnectivity

struct WatchSyncDiagnosticsView: View {
    private enum DestructiveAction: Identifiable {
        case clearQueue
        case clearAllFiles

        var id: Int {
            switch self {
            case .clearQueue: return 1
            case .clearAllFiles: return 2
            }
        }
    }

    @EnvironmentObject var viewModel: WatchViewModel

    @State private var refreshTick: Int = 0
    @State private var localBooksCount: Int = 0
    @State private var localSegmentsCount: Int = 0
    @State private var localEpisodeMetaCount: Int = 0
    @State private var localEpisodeFileCount: Int = 0
    @State private var audioFiles: [WatchStorageManager.WatchFileInfo] = []
    @State private var isForceSyncing: Bool = false
    @State private var isManualSyncing: Bool = false
    @State private var actionMessage: String?
    @State private var destructiveAction: DestructiveAction?
    @State private var isLogCaptureEnabled = DiagnosticLogStore.shared.isCaptureEnabled
    @State private var logStatusMessage: String? = nil

    private var session: WCSession? { WCSession.isSupported() ? WCSession.default : nil }

    // MARK: - Status helpers

    private var isActivated: Bool { session?.activationState == .activated }
    private var pendingCount: Int { viewModel.syncingBookIds.count + viewModel.syncingEpisodeIds.count }

    private var statusDot: Color {
        guard isActivated else { return .red }
        if !viewModel.isConnected { return .yellow }
        if pendingCount > 0 { return .yellow }
        return .green
    }

    private var statusTitle: String {
        guard isActivated else { return "Session Error" }
        if !viewModel.isConnected { return "Idle" }
        if pendingCount > 0 { return "Syncing" }
        return "Ready"
    }

    private var storageDetail: String {
        let totalBytes = audioFiles.reduce(0) { $0 + $1.size }
        let formatted = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        return "\(audioFiles.count) file\(audioFiles.count == 1 ? "" : "s") · \(formatted)"
    }

    var body: some View {
        List {
            // Status
            Section(header: Text("Status")) {
                // Connection dot + state
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusDot)
                        .frame(width: 10, height: 10)
                    Text(statusTitle)
                        .font(.headline)
                    Spacer()
                }
                .padding(.vertical, 2)

                // Audiobooks row
                HStack {
                    Text("Audiobooks")
                    Spacer()
                    Text("\(localBooksCount) on watch")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }

                // Podcasts row
                HStack {
                    Text("Podcasts")
                    Spacer()
                    Text("\(localEpisodeFileCount)/\(localEpisodeMetaCount) on watch")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }

                // Pending transfers — tappable when active
                if pendingCount > 0 {
                    NavigationLink(destination: PendingTransfersView().environmentObject(viewModel)) {
                        HStack {
                            Text("Pending")
                            Spacer()
                            Text("\(pendingCount) transfer\(pendingCount == 1 ? "" : "s")")
                                .foregroundColor(.yellow)
                                .font(.caption)
                        }
                    }
                } else if !viewModel.isConnected {
                    Text("Open Audara on iPhone to sync")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            // Storage
            Section(header: Text("Storage")) {
                NavigationLink(destination: WatchFilesView(audioFiles: audioFiles, onDelete: deleteAudioFile)) {
                    HStack {
                        Text("Files")
                        Spacer()
                        Text(storageDetail)
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                }
            }

            // Diagnostic Log
            Section(header: Text("Diagnostic Log")) {
                Toggle("Capture Log", isOn: Binding(
                    get: { isLogCaptureEnabled },
                    set: { newValue in
                        isLogCaptureEnabled = newValue
                        DiagnosticLogStore.shared.setCaptureEnabled(newValue)
                    }
                ))

                HStack {
                    Text("Buffered")
                    Spacer()
                    Text(logSummaryText())
                        .foregroundColor(.secondary)
                }

                Button("Send to iPhone") {
                    sendDiagnosticSnapshotToPhone()
                }

                Button("Clear Log", role: .destructive) {
                    DiagnosticLogStore.shared.clearLocal()
                    logStatusMessage = "Log cleared"
                }

                if let logStatusMessage {
                    Text(logStatusMessage)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            // Sync Actions
            Section(header: Text("Sync Actions")) {
                Button(action: forceSyncCheck) {
                    HStack {
                        if isForceSyncing {
                            ProgressView().scaleEffect(0.8).frame(width: 16, height: 16)
                        } else {
                            Image(systemName: "checkmark.circle.badge.questionmark")
                        }
                        Text("Check & Auto-Fix")
                    }
                }
                .disabled(isForceSyncing || isManualSyncing)

                Button(action: manualReconcile) {
                    HStack {
                        if isManualSyncing {
                            ProgressView().scaleEffect(0.8).frame(width: 16, height: 16)
                        } else {
                            Image(systemName: "wrench.and.screwdriver")
                        }
                        Text("Force Reconcile")
                    }
                }
                .disabled(isForceSyncing || isManualSyncing)

                if let actionMessage {
                    Text(actionMessage)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            // Danger Zone
            Section(header: Text("Danger Zone")) {
                Button("Clear Sync Queue") { destructiveAction = .clearQueue }
                Button("Delete All Files", role: .destructive) { destructiveAction = .clearAllFiles }
            }
        }
        .id(refreshTick)
        .navigationTitle("Diagnostics")
        .onAppear {
            refreshLocalCounts()
            refreshFiles()
            isLogCaptureEnabled = DiagnosticLogStore.shared.isCaptureEnabled
        }
        .onChange(of: refreshTick) { _old, _new in
            refreshLocalCounts()
            refreshFiles()
        }
        .alert(item: $destructiveAction) { action in
            switch action {
            case .clearQueue:
                return Alert(
                    title: Text("Clear Sync Queue?"),
                    message: Text("This will cancel in-progress and queued transfers on Watch, and request queue clearing on iPhone."),
                    primaryButton: .destructive(Text("Clear Queue")) { clearSyncQueue() },
                    secondaryButton: .cancel()
                )
            case .clearAllFiles:
                return Alert(
                    title: Text("Delete All Downloaded Files?"),
                    message: Text("This removes all downloaded audio files and local playback metadata from Watch."),
                    primaryButton: .destructive(Text("Delete All")) { clearAllFiles() },
                    secondaryButton: .cancel()
                )
            }
        }
    }

    private func boolText(_ v: Bool) -> String { v ? "yes" : "no" }

    private func logSummaryText() -> String {
        let summary = DiagnosticLogStore.shared.localSummary()
        return summary.lineCount == 0
            ? (summary.isEnabled ? "armed" : "off")
            : "\(summary.lineCount) lines"
    }

    private func sendDiagnosticSnapshotToPhone() {
        guard let session = session,
              session.activationState == .activated,
              session.isReachable else {
            logStatusMessage = "iPhone must be reachable to send snapshot"
            return
        }

        let logText = DiagnosticLogStore.shared.logText()
        guard !logText.isEmpty else {
            logStatusMessage = "Watch log is empty"
            return
        }

        var message: [String: Any] = [
            "action": "submitDiagnosticLogSnapshot",
            "device": "watch",
            "logText": logText,
            "timestamp": Date().timeIntervalSince1970
        ]
        for (key, value) in WatchDiagnosticLogSnapshot.deviceFields { message[key] = value }

        session.sendMessage(message, replyHandler: { _ in
            DispatchQueue.main.async {
                self.logStatusMessage = "Sent snapshot to iPhone"
            }
        }, errorHandler: { error in
            DispatchQueue.main.async {
                self.logStatusMessage = "Failed to send snapshot: \(error.localizedDescription)"
            }
        })
    }

    private func parseIPhoneStatusFromMessage(_ message: String) -> String {
        // Extract count information from force sync message
        // Example: "iPhone: 5/56 done, 3 pending"
        if message.contains("/") && message.contains("done") {
            return message.replacingOccurrences(of: "iPhone: ", with: "")
                        .replacingOccurrences(of: "iPhone sync: ", with: "")
        }
        return "--"
    }

    private func refreshFiles() {
        self.audioFiles = WatchStorageManager.shared.getStoredAudioFiles()
    }

    private func deleteAudioFile(at offsets: IndexSet) {
        let filesToDelete = offsets.map { audioFiles[$0] }

        for file in filesToDelete {
            // 1. Delete file and update cache via Storage Manager
            let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let fileURL = documentsURL.appendingPathComponent(file.name)
            try? FileManager.default.removeItem(at: fileURL)
            WatchStorageManager.shared.removeFile(filename: file.name)

            // 2. Notify iPhone of deletion
            notifyPhoneOfDeletion(filename: file.name)
        }

        audioFiles.remove(atOffsets: offsets)
    }

    private func notifyPhoneOfDeletion(filename: String) {
        guard let session = session, session.activationState == .activated, session.isReachable else { return }
        let message: [String: Any] = ["action": "watchDidDeleteFile", "filename": filename]
        session.sendMessage(message, replyHandler: nil, errorHandler: { error in
            #if DEBUG
            #if DEBUG
            print("❌ Failed to notify iPhone of file deletion: \(error)")
            #endif
            #endif
        })
    }

    private func clearSyncQueue() {
        guard let s = session else {
            return
        }

        // Count outstanding transfers before clearing
        let outstandingCount = s.outstandingFileTransfers.count

        // Cancel all outstanding file transfers
        for transfer in s.outstandingFileTransfers {
            transfer.cancel()
        }

        // Send message to iPhone to clear its sync queue
        if s.isReachable {
            let msg: [String: Any] = [
                "action": "clearSyncQueue",
                "from": "watch",
                "ts": Date().timeIntervalSince1970,
                "cancelledTransfers": outstandingCount
            ]
            s.sendMessage(msg, replyHandler: { _ in }, errorHandler: { _ in })
        }

        // Clear any local sync state
        clearLocalSyncState()

        // Trigger refresh
        refreshTick &+= 1
    }

    private func clearLocalSyncState() {
        // Clear any stored sync progress
        let keysToRemove = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("sync_") }
        for key in keysToRemove {
            UserDefaults.standard.removeObject(forKey: key)
        }

        // Clear any temporary sync files if they exist
        let tempDir = FileManager.default.temporaryDirectory
        do {
            let tempFiles = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            for file in tempFiles where file.lastPathComponent.hasPrefix("WatchSync_") {
                try FileManager.default.removeItem(at: file)
            }
        } catch {
            // Ignore cleanup errors
        }
    }
    
    private func forceSyncCheck() {
        #if DEBUG
        #if DEBUG
        print("⏺ Force Sync Check with Auto-Fix initiated by user from Diagnostics")
        #endif
        #endif

        isForceSyncing = true
        actionMessage = "Checking sync status and auto-fixing..."

        // Ensure WatchConnectivity session is activated
        guard let session = session else {
            actionMessage = "WatchConnectivity not supported"
            isForceSyncing = false
            return
        }

        // Activate session if not already activated
        if session.activationState != .activated {
            session.activate()
        }

        // Wait a moment for potential activation, then check connectivity
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if session.isReachable {
                // Send combined status check + auto-fix request
                let message: [String: Any] = [
                    "action": "requestStatusAndFix",
                    "from": "watchDiagnostics",
                    "timestamp": Date().timeIntervalSince1970,
                    "autoFix": true
                ]

                session.sendMessage(message, replyHandler: { reply in
                    DispatchQueue.main.async {
                        self.isForceSyncing = false

                        // Handle response with potential auto-fix results
                        if let status = reply["status"] as? String {
                            switch status {
                            case "reconciling":
                                self.actionMessage = "iPhone: Auto-fixing sync issues..."
                            case "fixed":
                                self.actionMessage = "iPhone: Checked audiobooks and podcasts"
                            case "healthy":
                                self.actionMessage = "iPhone: Audiobooks and podcasts healthy"
                            default:
                                if let message = reply["message"] as? String {
                                    self.actionMessage = "iPhone: \(message)"
                                } else if let syncProgress = reply["combinedSyncProgress"] as? [String: Any],
                                   let summary = syncProgress["summary"] as? String {
                                    self.actionMessage = "iPhone sync: \(summary)"
                                } else if let syncProgress = reply["syncProgress"] as? [String: Any],
                                   let summary = syncProgress["summary"] as? String {
                                    self.actionMessage = "iPhone sync: \(summary)"
                                } else {
                                    let completed = (reply["syncProgress"] as? [String: Any])?["completed"] as? Int ?? 0
                                    let total = reply["totalSegments"] as? Int ?? 0
                                    let outstanding = reply["outstandingTransfers"] as? Int ?? 0
                                    self.actionMessage = "iPhone: \(completed)/\(total) done, \(outstanding) pending"
                                }
                            }
                        } else {
                            self.actionMessage = "Sync check completed"
                        }

                        // Print detailed response for debugging
                        #if DEBUG
                        #if DEBUG
                        print("📊 FORCE SYNC WITH AUTO-FIX RESPONSE: \(reply)")
                        #endif
                        #endif

                        // Clear message after appropriate time (longer for fix operations)
                        let clearDelay = reply["status"] as? String == "reconciling" ? 8.0 : 5.0
                        DispatchQueue.main.asyncAfter(deadline: .now() + clearDelay) {
                            self.actionMessage = nil
                        }

                        // Refresh the diagnostics data
                        self.refreshTick &+= 1
                    }
                }, errorHandler: { error in
                    DispatchQueue.main.async {
                        self.isForceSyncing = false
                        self.actionMessage = "Failed to reach iPhone"
                        #if DEBUG
                        #if DEBUG
                        print("❌ Force sync check with auto-fix failed: \(error)")
                        #endif
                        #endif

                        // Clear error message after a moment
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                            self.actionMessage = nil
                        }
                    }
                })
            } else {
                self.isForceSyncing = false
                self.actionMessage = "iPhone not reachable - open Audara on iPhone"

                // Clear message after a moment
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                    self.actionMessage = nil
                }
            }
        }
    }

    private func manualReconcile() {
        #if DEBUG
        #if DEBUG
        print("🔧 Manual Reconcile initiated by user from Watch")
        #endif
        #endif

        isManualSyncing = true
        actionMessage = "Manually triggering reconciliation..."

        guard let session = session else {
            actionMessage = "WatchConnectivity not supported"
            isManualSyncing = false
            return
        }

        if session.activationState != .activated {
            session.activate()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if session.isReachable {
                let message: [String: Any] = [
                    "action": "requestReconcile",
                    "from": "watchManualTrigger",
                    "timestamp": Date().timeIntervalSince1970
                ]

                session.sendMessage(message, replyHandler: { reply in
                    DispatchQueue.main.async {
                        self.isManualSyncing = false

                        if let status = reply["status"] as? String {
                            switch status {
                            case "reconciling":
                                self.actionMessage = "iPhone: Manual reconciliation started"
                            case "completed":
                                self.actionMessage = "iPhone: Checked audiobooks and podcasts"
                            default:
                                if let message = reply["message"] as? String {
                                    self.actionMessage = "iPhone: \(message)"
                                } else {
                                    self.actionMessage = "iPhone: \(status)"
                                }
                            }
                        } else {
                            self.actionMessage = "Manual reconciliation triggered"
                        }

                        #if DEBUG
                        #if DEBUG
                        print("📊 MANUAL RECONCILE RESPONSE: \(reply)")
                        #endif
                        #endif

                        // Clear message after delay
                        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                            self.actionMessage = nil
                        }

                        // Refresh diagnostics
                        self.refreshTick &+= 1
                    }
                }, errorHandler: { error in
                    DispatchQueue.main.async {
                        self.isManualSyncing = false
                        self.actionMessage = "Failed to reach iPhone for reconcile"
                        #if DEBUG
                        #if DEBUG
                        print("❌ Manual reconcile failed: \(error)")
                        #endif
                        #endif

                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                            self.actionMessage = nil
                        }
                    }
                })
            } else {
                self.isManualSyncing = false
                self.actionMessage = "iPhone not reachable - open Audara on iPhone"

                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                    self.actionMessage = nil
                }
            }
        }
    }
}

// MARK: - Clear all downloaded files helper
extension WatchSyncDiagnosticsView {
    private func clearAllFiles() {
        // Get list of audio files to delete through WatchStorageManager
        let audioFilesToDelete = WatchStorageManager.shared.getStoredAudioFiles()

        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

        // Delete files and update cache through WatchStorageManager
        for fileInfo in audioFilesToDelete {
            let fileURL = documentsURL.appendingPathComponent(fileInfo.name)
            try? FileManager.default.removeItem(at: fileURL)
            WatchStorageManager.shared.removeFile(filename: fileInfo.name)
        }

        // Also clean up any remaining audio files that might not be tracked
        let strayAudioExtensions: Set<String> = ["m4a", "mp3", "m4b", "aac", "wav"]
        do {
            let files = try FileManager.default.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil)
            for url in files where strayAudioExtensions.contains(url.pathExtension.lowercased()) {
                try? FileManager.default.removeItem(at: url)
                // Note: These untracked files won't affect cache since they weren't in inventory
            }
        } catch {
            // Ignore cleanup errors in UI-cleanup context
        }

        // Also remove lightweight metadata entries
        let keysToRemove = UserDefaults.standard.dictionaryRepresentation().keys.filter { key in
            key.hasPrefix("local_meta_") ||
            key.hasPrefix("position_") ||
            key.hasPrefix("local_episode_meta_") ||
            key.hasPrefix("episode_position_") ||
            key.hasPrefix("episode_position_updated_") ||
            key.hasPrefix("episode_played_") ||
            key.hasPrefix("episode_archived_")
        }
        for key in keysToRemove { UserDefaults.standard.removeObject(forKey: key) }
        refreshTick &+= 1
    }

    private func refreshLocalCounts() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let urls = (try? FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        let audioExtensions: Set<String> = ["m4a", "mp3", "m4b", "aac", "wav"]
        var bookIds = Set<UUID>()
        var segmentCount = 0
        for url in urls where audioExtensions.contains(url.pathExtension.lowercased()) {
            let base = url.deletingPathExtension().lastPathComponent
            if let range = base.range(of: "_segment_") {
                let idStr = String(base[..<range.lowerBound])
                if let id = UUID(uuidString: idStr) {
                    bookIds.insert(id)
                    segmentCount += 1
                }
            } else if let id = UUID(uuidString: base) {
                bookIds.insert(id)
            }
        }
        localBooksCount = bookIds.count
        localSegmentsCount = segmentCount

        // Episode counts: meta keys = known, file prefix = actually on disk
        let episodeMetaKeys = UserDefaults.standard.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("local_episode_meta_") }
        localEpisodeMetaCount = episodeMetaKeys.count

        var episodeFileIds = Set<UUID>()
        for url in urls where audioExtensions.contains(url.pathExtension.lowercased()) {
            let base = url.deletingPathExtension().lastPathComponent
            if base.hasPrefix("episode_") {
                let idStr = String(base.dropFirst("episode_".count))
                if let id = UUID(uuidString: idStr) {
                    episodeFileIds.insert(id)
                }
            }
        }
        localEpisodeFileCount = episodeFileIds.count
    }
}

// MARK: - Pending Transfers View

struct PendingTransfersView: View {
    @EnvironmentObject var viewModel: WatchViewModel

    var body: some View {
        List {
            if viewModel.syncingBookIds.isEmpty && viewModel.syncingEpisodeIds.isEmpty {
                Text("No pending transfers")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                if !viewModel.syncingBookIds.isEmpty {
                    Section(header: Text("Audiobooks")) {
                        ForEach(Array(viewModel.syncingBookIds), id: \.self) { id in
                            let progress = viewModel.transferProgressByBook[id] ?? 0
                            VStack(alignment: .leading, spacing: 2) {
                                Text(viewModel.syncTitle(for: id))
                                    .font(.caption)
                                    .lineLimit(2)
                                if progress > 0 {
                                    Text("\(Int(progress * 100))%")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                } else {
                                    Text("Queued")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                if !viewModel.syncingEpisodeIds.isEmpty {
                    Section(header: Text("Podcasts")) {
                        ForEach(Array(viewModel.syncingEpisodeIds), id: \.self) { id in
                            let progress = viewModel.transferProgressByEpisode[id] ?? 0
                            VStack(alignment: .leading, spacing: 2) {
                                Text(viewModel.syncTitle(for: id, isEpisode: true))
                                    .font(.caption)
                                    .lineLimit(2)
                                if progress > 0 {
                                    Text("\(Int(progress * 100))%")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                } else {
                                    Text("Queued")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
        .navigationTitle("Pending")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Watch Files Detail View
struct WatchFilesView: View {
    let audioFiles: [WatchStorageManager.WatchFileInfo]
    let onDelete: (IndexSet) -> Void

    var body: some View {
        List {
            if audioFiles.isEmpty {
                Text("No files downloaded")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                ForEach(audioFiles) { file in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(resolvedDisplayName(for: file.name))
                            .font(.caption)
                            .lineLimit(2)
                        Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .onDelete(perform: onDelete)
            }
        }
        .navigationTitle("Files")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Resolve a raw filename (e.g. `<uuid>_segment_0.m4a` or `episode_<uuid>.m4a`)
    /// to a human-readable title using UserDefaults metadata keys.
    private func resolvedDisplayName(for filename: String) -> String {
        let base = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent

        // Episode file: "episode_<uuid>"
        if base.hasPrefix("episode_") {
            let idStr = String(base.dropFirst("episode_".count))
            if let id = UUID(uuidString: idStr),
               let meta = UserDefaults.standard.dictionary(forKey: "local_episode_meta_\(id.uuidString)") {
                let podcast = meta["podcastTitle"] as? String ?? ""
                let episode = meta["title"] as? String ?? ""
                if !podcast.isEmpty && !episode.isEmpty { return "\(podcast) – \(episode)" }
                if !episode.isEmpty { return episode }
                if !podcast.isEmpty { return podcast }
            }
            return filename
        }

        // Audiobook segment: "<uuid>_segment_<n>"
        if let range = base.range(of: "_segment_") {
            let idStr = String(base[..<range.lowerBound])
            if let id = UUID(uuidString: idStr),
               let meta = UserDefaults.standard.dictionary(forKey: "local_meta_\(id.uuidString)") {
                let title = meta["title"] as? String ?? ""
                let author = meta["author"] as? String ?? ""
                let segStr = String(base[range.upperBound...])
                let suffix = segStr.isEmpty ? "" : " [\(segStr)]"
                if !title.isEmpty { return title + suffix }
                if !author.isEmpty { return author + suffix }
            }
            return filename
        }

        // Bare UUID (legacy single-file audiobook)
        if let id = UUID(uuidString: base),
           let meta = UserDefaults.standard.dictionary(forKey: "local_meta_\(id.uuidString)") {
            let title = meta["title"] as? String ?? ""
            if !title.isEmpty { return title }
        }

        return filename
    }
}
