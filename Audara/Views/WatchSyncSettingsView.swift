import SwiftUI
import CoreData
import WatchConnectivity

@MainActor
final class WatchSyncStatusViewModel: ObservableObject {
    struct WatchInventoryStatus {
        let totalSegments: Int
        let bookSegmentCounts: [UUID: Int]
        let lastUpdated: Date
    }

    @Published private(set) var activationStateDescription = "Unavailable"
    @Published private(set) var isPaired = false
    @Published private(set) var isWatchAppInstalled = false
    @Published private(set) var isReachable = false
    @Published private(set) var hasPendingContent = false
    @Published private(set) var outstandingTransfers = 0
    @Published private(set) var activeSyncCount = 0
    @Published private(set) var watchAvailableStorageBytes: Int64?
    @Published private(set) var watchStorageUpdatedAt: Date?
    @Published private(set) var watchInventory: WatchInventoryStatus?
    @Published private(set) var isRefreshingInventory = false

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    var connectionStatusDescription: String {
        guard WCSession.isSupported() else { return "Unavailable" }
        guard isPaired else { return "Not paired" }
        guard isWatchAppInstalled else { return "App not installed" }
        guard activationStateDescription == "Activated" else { return activationStateDescription }
        return isReachable ? "Connected" : "Not connected"
    }

    var syncStatusDescription: String {
        if activeSyncCount > 0 {
            return "Syncing \(activeSyncCount) \(activeSyncCount == 1 ? "item" : "items")"
        }
        if outstandingTransfers > 0 {
            return "\(outstandingTransfers) \(outstandingTransfers == 1 ? "transfer queued" : "transfers queued")"
        }
        return "No sync in progress"
    }

    var watchStorageDescription: String {
        guard let bytes = watchAvailableStorageBytes else { return "Unavailable" }
        let byteText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        guard let updatedAt = watchStorageUpdatedAt else { return byteText }
        return "\(byteText) free (\(Self.relativeFormatter.localizedString(for: updatedAt, relativeTo: Date())))"
    }

    var watchFilesDescription: String {
        guard let watchInventory else { return isRefreshingInventory ? "Refreshing..." : "Unavailable" }
        let segmentText = "\(watchInventory.totalSegments) \(watchInventory.totalSegments == 1 ? "segment" : "segments")"
        return "\(segmentText) on Watch"
    }

    var rootSummary: String {
        [connectionStatusDescription, syncStatusDescription].joined(separator: " • ")
    }

    func refresh(includeInventory: Bool = false) {
        refreshSessionState()
        refreshSyncState()
        if includeInventory {
            requestWatchInventory()
        }
    }

    func requestWatchInventory() {
        guard !isRefreshingInventory,
              let session,
              session.activationState == .activated,
              session.isReachable else {
            return
        }

        isRefreshingInventory = true
        let message: [String: Any] = [
            "action": "requestFileInventory",
            "from": "iphoneStatus",
            "timestamp": Date().timeIntervalSince1970
        ]

        session.sendMessage(message, replyHandler: { [weak self] reply in
            DispatchQueue.main.async {
                self?.isRefreshingInventory = false
                self?.processWatchInventoryReply(reply)
            }
        }, errorHandler: { [weak self] _ in
            DispatchQueue.main.async {
                self?.isRefreshingInventory = false
            }
        })
    }

    private func refreshSessionState() {
        guard let session else {
            activationStateDescription = "Unavailable"
            isPaired = false
            isWatchAppInstalled = false
            isReachable = false
            hasPendingContent = false
            outstandingTransfers = 0
            return
        }

        switch session.activationState {
        case .notActivated:
            activationStateDescription = "Setting up"
        case .inactive:
            activationStateDescription = "Inactive"
        case .activated:
            activationStateDescription = "Activated"
        @unknown default:
            activationStateDescription = "Unknown"
        }

        isPaired = session.isPaired
        isWatchAppInstalled = session.isWatchAppInstalled
        isReachable = session.isReachable
        hasPendingContent = session.hasContentPending
        outstandingTransfers = session.outstandingFileTransfers.count
    }

    private func refreshSyncState() {
        let metrics = WatchSyncCoordinator.shared.getSyncHealthMetrics()
        watchAvailableStorageBytes = metrics["watchAvailableStorageBytes"] as? Int64
        watchStorageUpdatedAt = metrics["watchStorageUpdatedAt"] as? Date
        activeSyncCount = Self.fetchActiveSyncCount(in: PersistenceController.shared.viewContext)
    }

    private func processWatchInventoryReply(_ reply: [String: Any]) {
        guard let segmentFiles = reply["segmentFiles"] as? [[String: Any]] else { return }

        var bookCounts: [UUID: Int] = [:]
        var totalCount = 0

        for fileInfo in segmentFiles {
            guard let audiobookIdString = fileInfo["audiobookId"] as? String,
                  let audiobookId = UUID(uuidString: audiobookIdString) else {
                continue
            }
            bookCounts[audiobookId, default: 0] += 1
            totalCount += 1
        }

        watchInventory = WatchInventoryStatus(
            totalSegments: totalCount,
            bookSegmentCounts: bookCounts,
            lastUpdated: Date()
        )
    }

    /// Returns the number of SegmentSyncState records in an active sync state.
    /// Uses a single COUNT fetch with a predicate instead of faulting all Audiobooks and Segments.
    private static func fetchActiveSyncCount(in context: NSManagedObjectContext) -> Int {
        let request = NSFetchRequest<NSManagedObject>(entityName: "SegmentSyncState")
        request.predicate = NSPredicate(format: "state IN %@", ["queued", "transferring", "awaitingconfirmation"])
        request.resultType = .countResultType
        return (try? context.count(for: request)) ?? 0
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()
}

struct WatchSyncSettingsView: View {
    @AppStorage(AppPreferenceKey.watchMaxSyncSpaceMB) private var watchMaxSyncSpaceMB: Int = AppPreferences.defaultWatchMaxSyncSpaceMB
    @AppStorage(AppPreferenceKey.syncSubscribedPodcastsToWatch) private var syncSubscribedPodcastsToWatch = false
    @AppStorage(AppPreferenceKey.watchPlaylistSyncLimit) private var watchPlaylistSyncLimitRaw = WatchPlaylistSyncLimit.default.rawValue
    @AppStorage("autoCacheEpisodes") private var autoCacheEpisodes = true
    @StateObject private var watchStatus = WatchSyncStatusViewModel()

    private let refreshTicker = Timer.publish(every: 15, on: .main, in: .common).autoconnect()
    private let watchSyncSpaceOptions: [(label: String, mb: Int)] = [
        ("1 GB", 1024),
        ("2 GB", 2048),
        ("4 GB", 4096),
        ("8 GB", 8192),
        ("16 GB", 16384),
        ("32 GB", 32768),
        ("64 GB", 65536)
    ]

    var body: some View {
        List {
            statusSection
            syncSection
            configurationSection
        }
        .navigationTitle("Watch Sync")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
        .onAppear {
            watchStatus.refresh(includeInventory: true)
        }
        .onReceive(refreshTicker) { _ in
            watchStatus.refresh(includeInventory: true)
        }
        .onChange(of: watchMaxSyncSpaceMB) { _, newValue in
            updateWatchMaxSyncSpace(newValue)
        }
    }

    private var statusSection: some View {
        Section(header: Text("Status").foregroundColor(MartianTheme.textSecondary)) {
            statusRow(label: "Connection", value: watchStatus.connectionStatusDescription)
            statusRow(label: "Sync", value: watchStatus.syncStatusDescription)
            statusRow(label: "Pairing", value: watchStatus.isPaired ? "Paired" : "Not paired")
            statusRow(label: "Watch App", value: watchStatus.isWatchAppInstalled ? "Installed" : "Not installed")
            statusRow(label: "Watch Storage", value: watchStatus.watchStorageDescription)
            statusRow(label: "Watch Files", value: watchStatus.watchFilesDescription)
        }
    }

    private var configurationSection: some View {
        Section(
            header: Text("Configuration").foregroundColor(MartianTheme.textSecondary),
            footer: playlistSyncLimitFooter
        ) {
            Picker("Max Watch Sync Space", selection: $watchMaxSyncSpaceMB) {
                ForEach(watchSyncSpaceOptions, id: \.mb) { option in
                    Text(option.label).tag(option.mb)
                }
            }
            .martianListRow()

            Picker("Playlist Episodes on Watch", selection: $watchPlaylistSyncLimitRaw) {
                ForEach(WatchPlaylistSyncLimit.allCases) { option in
                    Text(option.displayName).tag(option.rawValue)
                }
            }
            .martianListRow()
            .onChange(of: watchPlaylistSyncLimitRaw) { _, _ in
                applyPlaylistSyncLimitChange()
            }
        }
    }

    private var playlistSyncLimitFooter: some View {
        Text(
            autoCacheEpisodes
            ? "How many episodes of each \"Sync to Watch\" playlist are kept ready on Apple Watch. Episodes are downloaded automatically when needed."
            : "How many episodes of each \"Sync to Watch\" playlist are kept ready on Apple Watch. Turn on \"Auto-cache episodes\" in Playback settings so not-yet-downloaded episodes can sync."
        )
        .font(MartianTheme.Typography.rowMeta)
        .foregroundColor(MartianTheme.textSecondary)
    }

    private var syncSection: some View {
        Section(header: Text("Sync").foregroundColor(MartianTheme.textSecondary)) {
            Toggle(isOn: $syncSubscribedPodcastsToWatch) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sync Podcasts to Watch")
                        .foregroundColor(MartianTheme.textPrimary)
                    Text("Auto-sync On Deck and Continue Listening episodes to Apple Watch")
                        .font(MartianTheme.Typography.rowMeta)
                        .foregroundColor(MartianTheme.textSecondary)
                }
            }
            .martianListRow()
            .onChange(of: syncSubscribedPodcastsToWatch) { _, enabled in
                if !enabled {
                    stopSubscribedPodcastAutoSyncs()
                }
            }
        }
    }

    private func statusRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .foregroundColor(MartianTheme.textPrimary)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .martianListRow()
    }

    private func updateWatchMaxSyncSpace(_ newValue: Int) {
        let sanitized = AppPreferences.sanitizeWatchMaxSyncSpaceMB(newValue)
        if sanitized != newValue {
            watchMaxSyncSpaceMB = sanitized
            return
        }
        AppPreferences.setWatchMaxSyncSpaceMB(sanitized)
        WatchConnectivityManager.shared.pushWatchPreferencesToWatch()
    }

    /// Re-derive the synced playlist set after the per-playlist episode cap changes:
    /// download any newly-included episodes, re-enqueue transfers, and refresh the
    /// Watch's authoritative library so it keeps exactly the new set.
    private func applyPlaylistSyncLimitChange() {
        guard FeatureFlags.watchSyncEnabled else { return }
        PodcastDownloadManager.shared.reconcileProtectedReadinessDownloads(reason: "playlist-sync-limit-changed")
        let watchManager = WatchConnectivityManager.shared
        watchManager.invalidatePlaylistsCache()
        watchManager.sendAuthoritativeLibraryList()
        WatchSyncCoordinator.shared.recomputePlaylistSyncEligibility()
    }

    private func stopSubscribedPodcastAutoSyncs() {
        guard FeatureFlags.watchSyncEnabled else { return }

        let request: NSFetchRequest<Episode> = Episode.fetchRequest()
        request.predicate = NSPredicate(
            format: "podcast.subscribed != nil AND watchSyncState.shouldSync == YES AND watchSyncState.state IN %@",
            ["queued", "transferring", "awaitingConfirmation", "awaitingconfirmation"]
        )

        if let episodes = try? PersistenceController.shared.viewContext.fetch(request) {
            for episode in episodes {
                WatchSyncCoordinator.shared.cancelEpisodeTransfer(for: episode)
            }
        }
    }
}
