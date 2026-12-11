//
//  SettingsView.swift
//  Audara
//
//  App settings and preferences
//

import SwiftUI
import CoreData
import os
import UIKit

private let logSettings = Logger(subsystem: "com.audara.app", category: "settings")

struct SettingsView: View {
    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    @AppStorage("autoDownloadNewEpisodes") private var autoDownloadNewEpisodes = false
    @AppStorage("autoCacheEpisodes") private var autoCacheEpisodes = true
    @AppStorage(AppPreferenceKey.preferredTheme) private var preferredThemeRaw: String = AppTheme.dark.rawValue
    @AppStorage(AppPreferenceKey.skipForwardInterval) private var skipForwardRaw: Double = 15
    @AppStorage(AppPreferenceKey.skipBackwardInterval) private var skipBackwardRaw: Double = 15
    @AppStorage(AppPreferenceKey.resumeRewindEnabled) private var resumeRewindEnabled: Bool = true
    @AppStorage(AppPreferenceKey.resumeRewindThreshold) private var resumeRewindThreshold: Double = AppPreferences.defaultResumeRewindThreshold
    @AppStorage(AppPreferenceKey.resumeRewindAmount) private var resumeRewindAmount: Double = AppPreferences.defaultResumeRewindAmount
    @AppStorage(AppPreferenceKey.accentColor) private var accentColorRaw: String = AccentColorOption.default.rawValue
    @AppStorage(AppPreferenceKey.playlistAutoAdvanceEnabled) private var playlistAutoAdvanceEnabled: Bool = false
    @StateObject private var watchStatus = WatchSyncStatusViewModel()

    private let refreshTicker = Timer.publish(every: 15, on: .main, in: .common).autoconnect()

    private var headerRow: some View {
        Text("Settings")
            .font(MartianTheme.Typography.pageTitle)
            .foregroundColor(MartianTheme.textPrimary)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
            .padding(.top, MartianTheme.Layout.topInset(for: screenClass))
            .padding(.bottom, ScrollTitleHeaderLayout.titleBottomSpacing)
    }

    var body: some View {
        ZStack {
            MartianTheme.backgroundGradient
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerRow

            List {
                Section {
                    NavigationLink(destination: playbackSettingsView) {
                        SettingsNavigationRow(
                            title: "Playback",
                            subtitle: playbackSettingsSummary,
                            systemImage: "goforward.15"
                        )
                    }
                    .martianListRow()
                }

                Section {
                    NavigationLink(destination: AppearanceSettingsView()) {
                        SettingsNavigationRow(
                            title: "Appearance",
                            subtitle: preferredTheme.displayName,
                            systemImage: "paintbrush"
                        )
                    }
                    .martianListRow()
                }

                Section {
                    NavigationLink(destination: PodcastDownloadsSettingsView()) {
                        SettingsNavigationRow(
                            title: "Podcasts & Downloads",
                            subtitle: podcastsAndDownloadsSummary,
                            systemImage: "arrow.down.circle"
                        )
                    }
                    .martianListRow()
                }

                if FeatureFlags.storytellerEnabled {
                    Section {
                        NavigationLink(destination: StorytellerSettingsView()) {
                            SettingsNavigationRow(
                                title: "Storyteller",
                                subtitle: StorytellerAccountStore.shared.account.map { "Connected as \($0.username)" } ?? "Add books from your Storyteller server",
                                systemImage: "books.vertical"
                            )
                        }
                        .martianListRow()
                    }
                }

                if FeatureFlags.pinepodsEnabled {
                    Section {
                        NavigationLink(destination: PinePodsSettingsView()) {
                            SettingsNavigationRow(
                                title: "PinePods",
                                subtitle: PinePodsAccountStore.shared.account.map { _ in
                                    PinePodsAccountStore.shared.needsAttention ? "Needs attention" : "Linked"
                                } ?? "Keep play position in sync with your PinePods server",
                                systemImage: "arrow.triangle.2.circlepath"
                            )
                        }
                        .martianListRow()
                    }
                }

                if FeatureFlags.watchSyncEnabled {
                    Section {
                        NavigationLink(destination: WatchSyncSettingsView()) {
                            SettingsNavigationRow(
                                title: "Apple Watch",
                                subtitle: watchStatus.rootSummary,
                                systemImage: "applewatch"
                            )
                        }
                        .martianListRow()
                    }
                }

                Section {
                    NavigationLink(destination: DataManagementView()) {
                        SettingsNavigationRow(
                            title: "Data",
                            subtitle: "Export & import library data",
                            systemImage: "arrow.up.arrow.down"
                        )
                    }
                    .martianListRow()
                }

                Section {
                    NavigationLink(destination: AboutView()) {
                        SettingsNavigationRow(
                            title: "About",
                            subtitle: versionSummary,
                            systemImage: "info.circle"
                        )
                    }
                    .martianListRow()
                }

                if FeatureFlags.diagnosticsEnabled && FeatureFlags.watchSyncEnabled {
                    Section {
                        NavigationLink(destination: SyncDiagnosticsView()) {
                            SettingsNavigationRow(
                                title: "Diagnostics",
                                subtitle: "Logs, queue, and maintenance tools",
                                systemImage: "waveform.badge.magnifyingglass"
                            )
                        }
                        .martianListRow()
                    }
                }
            }
            .martianListStyle()
            .onAppear {
                watchStatus.refresh()
            }
            .onReceive(refreshTicker) { _ in
                watchStatus.refresh()
            }
            .onChange(of: skipForwardRaw) { _, newValue in
                AppPreferences.setSkipForwardInterval(newValue)
                MediaPlayerManager.shared.refreshSkipIntervals()
            }
            .onChange(of: skipBackwardRaw) { _, newValue in
                AppPreferences.setSkipBackwardInterval(newValue)
                MediaPlayerManager.shared.refreshSkipIntervals()
            }
            } // VStack
        }
        .toolbarBackground(.hidden, for: .navigationBar)
    }

    private var preferredTheme: AppTheme {
        AppTheme(rawValue: preferredThemeRaw) ?? .dark
    }

    private var playbackSettingsSummary: String {
        var parts = ["Forward \(Int(skipForwardRaw)) sec", "Rewind \(Int(skipBackwardRaw)) sec"]
        if resumeRewindEnabled {
            parts.append("Resume rewind on")
        }
        return parts.joined(separator: " • ")
    }

    private var podcastsAndDownloadsSummary: String {
        let downloadsText = autoDownloadNewEpisodes ? "Auto-download on" : "Auto-download off"
        let cacheText = autoCacheEpisodes ? "Cache on" : "Cache off"
        return "\(downloadsText) • \(cacheText)"
    }

    private var versionSummary: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "Version \(version) (\(build))"
    }

    private var playbackSettingsView: some View {
        List {
            Section(header: Text("Skip Intervals").foregroundColor(MartianTheme.textSecondary)) {
                Picker("Forward Skip", selection: $skipForwardRaw) {
                    ForEach([10.0, 15.0, 30.0], id: \.self) { interval in
                        Text("\(Int(interval)) seconds").tag(interval)
                    }
                }
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()

                Picker("Rewind", selection: $skipBackwardRaw) {
                    ForEach([10.0, 15.0, 30.0], id: \.self) { interval in
                        Text("\(Int(interval)) seconds").tag(interval)
                    }
                }
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()
            }

            Section(header: Text("Resume Rewind").foregroundColor(MartianTheme.textSecondary),
                    footer: Text("Automatically rewinds a few seconds when you resume after a long pause.")
                        .foregroundColor(MartianTheme.textSecondary)) {
                Toggle("Rewind after long pause", isOn: $resumeRewindEnabled)
                    .foregroundColor(MartianTheme.textPrimary)
                    .martianListRow()

                if resumeRewindEnabled {
                    Picker("After pausing for", selection: $resumeRewindThreshold) {
                        Text("1 minute").tag(60.0)
                        Text("5 minutes").tag(300.0)
                        Text("10 minutes").tag(600.0)
                        Text("30 minutes").tag(1800.0)
                    }
                    .foregroundColor(MartianTheme.textPrimary)
                    .martianListRow()

                    Picker("Rewind amount", selection: $resumeRewindAmount) {
                        Text("5 seconds").tag(5.0)
                        Text("10 seconds").tag(10.0)
                        Text("20 seconds").tag(20.0)
                        Text("30 seconds").tag(30.0)
                    }
                    .foregroundColor(MartianTheme.textPrimary)
                    .martianListRow()
                }
            }

            Section(footer: Text("When an episode in a playlist ends, automatically start the next item.")
                        .foregroundColor(MartianTheme.textSecondary)) {
                Toggle("Auto-play next item", isOn: $playlistAutoAdvanceEnabled)
                    .foregroundColor(MartianTheme.textPrimary)
                    .martianListRow()
            }
        }
        .navigationTitle("Playback")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
        .animation(.default, value: resumeRewindEnabled)
    }

}

private struct AppearanceSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppPreferenceKey.preferredTheme) private var preferredThemeRaw: String = AppTheme.dark.rawValue
    @AppStorage(AppPreferenceKey.accentColor) private var accentColorRaw: String = AccentColorOption.default.rawValue

    var body: some View {
        List {
            Section(header: Text("Appearance").foregroundColor(MartianTheme.textSecondary)) {
                Picker("Theme", selection: $preferredThemeRaw) {
                    ForEach(AppTheme.allCases) { theme in
                        Text(theme.displayName).tag(theme.rawValue)
                    }
                }
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()
            }

            Section(header: Text("Accent Colour").foregroundColor(MartianTheme.textSecondary)) {
                accentColourPicker
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
    }

    private var accentColourPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: 3), spacing: 16) {
                ForEach(AccentColorOption.allCases) { option in
                    Button {
                        accentColorRaw = option.rawValue
                    } label: {
                        ZStack {
                            Circle()
                                .fill(option.color)
                                .frame(width: 44, height: 44)
                            if accentColorRaw == option.rawValue {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.bold))
                                    .foregroundColor(.white)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.swatchName(for: colorScheme))
                    .accessibilityAddTraits(accentColorRaw == option.rawValue ? [.isSelected] : [])
                }
            }
            .padding(.vertical, 4)

            Text((AccentColorOption(rawValue: accentColorRaw) ?? .default).swatchName(for: colorScheme))
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .padding(.vertical, 8)
        .martianListRow()
    }
}

extension AccentColorOption {
    /// Name shown under the Appearance swatches. Both blues used to read "Blue"; the stored
    /// identifiers (`rawValue`) and the colours are unchanged.
    /// The default blue is pale in dark mode and deeper in light mode, so its name follows.
    func swatchName(for scheme: ColorScheme) -> String {
        switch self {
        case .nativeBlue: return scheme == .dark ? "Periwinkle" : "Royal Blue"
        case .cobaltBlue: return "Azure"
        default: return displayName
        }
    }
}

private struct SettingsNavigationRow: View {
    let title: String
    let subtitle: String
    let systemImage: String

    @Environment(\.appAccent) private var appAccent

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundColor(appAccent)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(MartianTheme.Typography.rowTitle)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundColor(MartianTheme.textPrimary)
                Text(subtitle)
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

struct PodcastDownloadsSettingsView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.appAccent) private var appAccent

    @AppStorage("autoDownloadNewEpisodes") private var autoDownloadNewEpisodes = false
    @AppStorage("autoDownloadKeepLatestCount") private var autoDownloadKeepLatestCount = 3
    @AppStorage("autoDownloadNewEpisodesSeeded") private var autoDownloadNewEpisodesSeeded = false
    @AppStorage("autoCacheEpisodes") private var autoCacheEpisodes = true
    @AppStorage("downloadOnCellular") private var downloadOnCellular = false
    @AppStorage("maxStorageMB") private var maxStorageMB = 0

    @State private var storageDashboard = PodcastStorageDashboardSnapshot.empty
    @State private var maxStorageEnforcementTask: Task<Void, Never>?
    @State private var isRunningStorageCleanup = false
    @State private var cleanupAlertMessage: String?
    @State private var isDeletingAllDownloads = false
    @State private var showDeleteAllDownloadsConfirmation = false
    @State private var diagnosticsRefreshID = UUID()

    private let autoDownloadKeepOptions: [(label: String, count: Int)] = [
        ("1 episode", 1),
        ("3 episodes", 3),
        ("5 episodes", 5)
    ]

    private let maxStorageOptions: [(label: String, mb: Int)] = [
        ("5 GB", 5_000),
        ("10 GB", 10_000),
        ("15 GB", 15_000),
        ("25 GB", 25_000),
        ("50 GB", 50_000),
        ("Unlimited", 0)
    ]

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1_000_000 {
            return "< 1 MB"
        } else if bytes < 1_000_000_000 {
            return "\(bytes / 1_000_000) MB"
        } else {
            return String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
        }
    }

    private func formatFileCount(_ count: Int, emptyText: String = "0 files") -> String {
        guard count > 0 else { return emptyText }
        return count == 1 ? "1 file" : "\(count) files"
    }

    var body: some View {
        List {
            Section(header: Text("Downloads").foregroundColor(MartianTheme.textSecondary)) {
                Toggle(isOn: $autoDownloadNewEpisodes) {
                    settingsToggleCopy(
                        title: "Auto-download new episodes",
                        subtitle: "Downloads new podcast episodes on Wi-Fi"
                    )
                }
                .martianListRow()
                .onChange(of: autoDownloadNewEpisodes) { _, enabled in
                    if enabled {
                        seedAutoDownloadIfNeeded()
                        triggerAutoDownloadBackfill()
                    }
                }

                if autoDownloadNewEpisodes {
                    Picker("Keep latest", selection: $autoDownloadKeepLatestCount) {
                        ForEach(autoDownloadKeepOptions, id: \.count) { option in
                            Text(option.label).tag(option.count)
                        }
                    }
                    .foregroundColor(MartianTheme.textPrimary)
                    .martianListRow()
                    .onChange(of: autoDownloadKeepLatestCount) { _, newValue in
                        trimAutoNewDownloadsIfNeeded(newValue)
                    }
                }

                Toggle(isOn: $autoCacheEpisodes) {
                    settingsToggleCopy(
                        title: "Auto-cache played episodes",
                        subtitle: "Keeps streamed episodes available for offline replay"
                    )
                }
                .martianListRow()

                Toggle(isOn: $downloadOnCellular) {
                    settingsToggleCopy(
                        title: "Download on cellular",
                        subtitle: "Allow proactive prefetch over cellular data"
                    )
                }
                .martianListRow()

                Picker("Podcast storage limit", selection: $maxStorageMB) {
                    ForEach(maxStorageOptions, id: \.mb) { option in
                        Text(option.label).tag(option.mb)
                    }
                }
                .foregroundColor(MartianTheme.textPrimary)
                .martianListRow()
                .onChange(of: maxStorageMB) { _, _ in
                    // Debounce: cancel any pending maintenance and wait 3s.
                    // User may keep adjusting before settling on a value.
                    maxStorageEnforcementTask?.cancel()
                    maxStorageEnforcementTask = Task {
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled else { return }
                        _ = await StorageService.shared.performPodcastStorageMaintenance(
                            container: PersistenceController.shared.container,
                            bypassGeneralThrottle: true,
                            allowOrphanScan: false
                        )
                        guard !Task.isCancelled else { return }
                        await refreshStorageUsage()
                    }
                }
            }

            Section(header: Text("Storage Usage").foregroundColor(MartianTheme.textSecondary)) {
                storageUsageRow(
                    title: "Total podcasts",
                    subtitle: storageDashboard.totalPodcastFileCount == 0
                        ? "No podcast audio on disk"
                        : "\(formatFileCount(storageDashboard.totalPodcastFileCount)) on disk",
                    value: formatBytes(storageDashboard.totalPodcastsBytes)
                )
                .martianListRow()

                storageUsageRow(
                    title: "Auto-download new",
                    subtitle: formatFileCount(storageDashboard.autoNew.fileCount, emptyText: "No auto-downloaded episodes"),
                    value: formatBytes(storageDashboard.autoNew.bytes)
                )
                .martianListRow()

                storageUsageRow(
                    title: "Auto-cache",
                    subtitle: formatFileCount(storageDashboard.autoCache.fileCount, emptyText: "No auto-cached episodes"),
                    value: formatBytes(storageDashboard.autoCache.bytes)
                )
                .martianListRow()

                storageUsageRow(
                    title: "Manual downloads",
                    subtitle: formatFileCount(storageDashboard.manual.fileCount, emptyText: "No manual downloads"),
                    value: formatBytes(storageDashboard.manual.bytes)
                )
                .martianListRow()

                if storageDashboard.untracked.fileCount > 0 {
                    storageUsageRow(
                        title: "Untracked files",
                        subtitle: formatFileCount(storageDashboard.untracked.fileCount),
                        value: formatBytes(storageDashboard.untracked.bytes)
                    )
                    .martianListRow()
                }

                storageUsageRow(
                    title: "Audiobooks",
                    subtitle: "Imported audiobook files",
                    value: formatBytes(storageDashboard.audiobooksBytes)
                )
                .martianListRow()

                storageUsageRow(
                    title: "Segments",
                    subtitle: "Watch sync and segmented audiobook files",
                    value: formatBytes(storageDashboard.segmentsBytes)
                )
                .martianListRow()
            }

            Section(header: Text("Background Refresh").foregroundColor(MartianTheme.textSecondary)) {
                backgroundDiagnosticRow(
                    title: "Background App Refresh",
                    subtitle: "iOS setting",
                    value: backgroundDiagnosticString(
                        BackgroundRefreshDiagnostics.backgroundRefreshStatus,
                        emptyText: "Unknown"
                    )
                )
                .martianListRow()

                backgroundDiagnosticRow(
                    title: "Task registered",
                    subtitle: backgroundDiagnosticDate(BackgroundRefreshDiagnostics.lastRegistrationAt),
                    value: backgroundDiagnosticBool(BackgroundRefreshDiagnostics.lastRegistrationSucceeded)
                )
                .martianListRow()

                backgroundDiagnosticRow(
                    title: "Last scheduled",
                    subtitle: backgroundDiagnosticDate(BackgroundRefreshDiagnostics.lastSubmissionAt),
                    value: backgroundDiagnosticBool(BackgroundRefreshDiagnostics.lastSubmissionSucceeded)
                )
                .martianListRow()

                backgroundDiagnosticRow(
                    title: "Last started",
                    subtitle: "BGTaskScheduler launch",
                    value: backgroundDiagnosticDate(BackgroundRefreshDiagnostics.lastStartedAt)
                )
                .martianListRow()

                backgroundDiagnosticRow(
                    title: "Last completed",
                    subtitle: backgroundDiagnosticDate(BackgroundRefreshDiagnostics.lastCompletedAt),
                    value: backgroundDiagnosticBool(BackgroundRefreshDiagnostics.lastCompletedSuccessfully)
                )
                .martianListRow()

                backgroundDiagnosticRow(
                    title: "Last result",
                    subtitle: "Refresh summary",
                    value: backgroundDiagnosticString(BackgroundRefreshDiagnostics.lastSummary)
                )
                .martianListRow()

                backgroundDiagnosticRow(
                    title: "Last skipped",
                    subtitle: "Cooldown or fresh",
                    value: backgroundDiagnosticDate(BackgroundRefreshDiagnostics.lastSkippedAt)
                )
                .martianListRow()

                Button {
                    BackgroundRefreshDiagnostics.recordBackgroundRefreshStatus(
                        UIApplication.shared.backgroundRefreshStatus
                    )
                    diagnosticsRefreshID = UUID()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.clockwise")
                            .foregroundColor(appAccent)
                        Text("Refresh diagnostics")
                            .foregroundColor(appAccent)
                        Spacer()
                    }
                }
                .martianListRow()
            }
            .id(diagnosticsRefreshID)

            Section(header: Text("Maintenance").foregroundColor(MartianTheme.textSecondary)) {
                Button {
                    runStorageCleanupNow()
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Run cleanup now")
                                .foregroundColor(isRunningStorageCleanup ? MartianTheme.textSecondary : appAccent)
                            Text("Scans for untracked podcast files and reapplies storage limits")
                                .font(MartianTheme.Typography.rowMeta)
                                .foregroundColor(MartianTheme.textSecondary)
                        }

                        Spacer()

                        if isRunningStorageCleanup {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .foregroundColor(appAccent)
                        }
                    }
                }
                .disabled(isRunningStorageCleanup)
                .martianListRow()

                Button(role: .destructive) {
                    showDeleteAllDownloadsConfirmation = true
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Delete all downloads")
                                .foregroundColor(isDeletingAllDownloads ? MartianTheme.textSecondary : .red)
                            Text("Removes all downloaded episode audio files")
                                .font(MartianTheme.Typography.rowMeta)
                                .foregroundColor(MartianTheme.textSecondary)
                        }

                        Spacer()

                        if isDeletingAllDownloads {
                            ProgressView()
                        }
                    }
                }
                .disabled(isDeletingAllDownloads || storageDashboard.totalPodcastsBytes == 0)
                .martianListRow()
            }
        }
        .onAppear {
            Task {
                await refreshStorageUsage()
            }
        }
        .alert(
            "Cleanup Complete",
            isPresented: Binding(
                get: { cleanupAlertMessage != nil },
                set: { if !$0 { cleanupAlertMessage = nil } }
            )
        ) {
            Button("OK") { cleanupAlertMessage = nil }
        } message: {
            Text(cleanupAlertMessage ?? "")
        }
        .confirmationDialog(
            "Delete All Downloads?",
            isPresented: $showDeleteAllDownloadsConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete All", role: .destructive) {
                deleteAllDownloadsNow()
            }
        } message: {
            Text(deleteAllConfirmationMessage)
        }
        .navigationTitle("Podcasts & Downloads")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
    }

    private func settingsToggleCopy(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .foregroundColor(MartianTheme.textPrimary)
            Text(subtitle)
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
        }
    }

    private func storageUsageRow(title: String, subtitle: String, value: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundColor(MartianTheme.textPrimary)
                Text(subtitle)
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
            }

            Spacer()

            Text(value)
                .foregroundColor(MartianTheme.textPrimary)
        }
    }

    private func backgroundDiagnosticRow(title: String, subtitle: String, value: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundColor(MartianTheme.textPrimary)
                Text(subtitle)
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                    .lineLimit(2)
            }

            Spacer()

            Text(value)
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textPrimary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func backgroundDiagnosticString(_ key: String, emptyText: String = "Not recorded") -> String {
        let value = UserDefaults.standard.string(forKey: key) ?? ""
        return value.isEmpty ? emptyText : value
    }

    private func backgroundDiagnosticBool(_ key: String) -> String {
        guard UserDefaults.standard.object(forKey: key) != nil else { return "Unknown" }
        return UserDefaults.standard.bool(forKey: key) ? "Yes" : "No"
    }

    private func backgroundDiagnosticDate(_ key: String) -> String {
        guard let date = UserDefaults.standard.object(forKey: key) as? Date else {
            return "Never"
        }
        return date.formatted(date: .abbreviated, time: .standard)
    }

    @MainActor
    private func refreshStorageUsage() async {
        storageDashboard = await StorageService.shared.podcastStorageDashboardSnapshot(
            container: PersistenceController.shared.container
        )
    }

    private func runStorageCleanupNow() {
        guard !isRunningStorageCleanup else { return }
        isRunningStorageCleanup = true

        Task {
            let result = await StorageService.shared.performPodcastStorageMaintenance(
                container: PersistenceController.shared.container,
                bypassGeneralThrottle: true,
                allowOrphanScan: true,
                bypassOrphanScanThrottle: true
            )
            await refreshStorageUsage()

            await MainActor.run {
                cleanupAlertMessage = cleanupSummaryText(for: result)
                isRunningStorageCleanup = false
            }
        }
    }

    private var deleteAllConfirmationMessage: String {
        let base = "This will permanently remove all downloaded episode audio. Episodes will stream from the internet instead."
        if autoCacheEpisodes {
            return base + " Auto-cache is on, so episodes will re-download as you play them."
        }
        return base
    }

    private func deleteAllDownloadsNow() {
        guard !isDeletingAllDownloads else { return }
        isDeletingAllDownloads = true

        let excludedId = (AudioManager.shared.currentPlayable as? Episode)?.id

        Task {
            PodcastDownloadManager.shared.deleteAllDownloads(excluding: excludedId)
            await refreshStorageUsage()
            isDeletingAllDownloads = false
        }
    }

    private func cleanupSummaryText(for result: PodcastStorageMaintenanceResult) -> String {
        if result.orphanFilesDeleted == 0,
           result.autoCacheEvictions == 0,
           result.hardCapBytesFreed == 0 {
            return "No cleanup was needed."
        }

        var parts: [String] = []
        if result.orphanFilesDeleted > 0 {
            parts.append(
                "Deleted \(result.orphanFilesDeleted) untracked \(result.orphanFilesDeleted == 1 ? "file" : "files") and freed \(formatBytes(result.orphanBytesFreed))."
            )
        }
        if result.autoCacheEvictions > 0 {
            parts.append(
                "Evicted \(result.autoCacheEvictions) auto-cached \(result.autoCacheEvictions == 1 ? "file" : "files")."
            )
        }
        if result.hardCapBytesFreed > 0 {
            parts.append("Freed \(formatBytes(result.hardCapBytesFreed)) to enforce the podcast storage limit.")
        }
        return parts.joined(separator: " ")
    }

    private func seedAutoDownloadIfNeeded() {
        guard !autoDownloadNewEpisodesSeeded else { return }
        let request: NSFetchRequest<Podcast> = Podcast.fetchRequest()
        if let podcasts = try? viewContext.fetch(request) {
            for podcast in podcasts {
                podcast.autoDownload = true
            }
            do { try viewContext.save() } catch { logSettings.error("Core Data save failed: \(error)") }
        }
        autoDownloadNewEpisodesSeeded = true
    }

    private func trimAutoNewDownloadsIfNeeded(_ keepLatest: Int) {
        guard keepLatest > 0 else { return }
        PodcastDownloadManager.shared.trimAllAutoNewDownloads(keepLatest: keepLatest)
    }

    private func triggerAutoDownloadBackfill() {
        let maxDownloads = UserDefaults.standard.integer(forKey: "autoDownloadMaxPerSession")
        Task.detached(priority: .background) {
            await MainActor.run {
                PodcastDownloadManager.shared.autoDownloadExistingNewEpisodes(
                    trigger: .manual,
                    maxDownloads: maxDownloads > 0 ? maxDownloads : nil
                )
            }
        }
    }

}
