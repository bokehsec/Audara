//
//  DataManagementView.swift
//  Audara
//
//  UI for exporting and importing library data.
//

import SwiftUI
import UIKit
import CoreData
import UniformTypeIdentifiers
import os

struct DataManagementView: View {
    @Environment(\.screenClass) private var screenClass

    @StateObject private var importService = DataImportService()
    @State private var isExporting = false
    @State private var exportedFileURL: URL?
    @State private var showShareSheet = false
    @State private var showFilePicker = false
    @State private var showImportPreview = false
    @State private var parsedExport: AudaraExport?
    @State private var errorMessage: String?
    @State private var showError = false
    @State private var pendingAudiobooks: [Audiobook] = []

    // iCloud backup
    @AppStorage(AppPreferenceKey.icloudBackupEnabled) private var icloudBackupEnabled = false
    @AppStorage(AppPreferenceKey.icloudBackupLastSuccessAt) private var lastBackupAt: Double = 0
    @State private var isBackingUp = false
    @State private var backupUnavailable = false
    @State private var backupStatusMessage: String?
    @State private var availableBackups: [BackupSnapshot] = []
    @State private var showRestoreConfirm = false
    @State private var restoreCandidate: BackupSnapshot?

    var body: some View {
        List {
            icloudBackupSection
            exportSection
            importSection
            if !pendingAudiobooks.isEmpty {
                pendingSection
            }
            infoSection
        }
        .navigationTitle("Data Management")
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
        .onAppear {
            refreshPendingAudiobooks()
            refreshBackupState()
        }
        .sheet(isPresented: $showShareSheet) {
            if let url = exportedFileURL {
                ShareSheetView(activityItems: [url])
            }
        }
        .sheet(isPresented: $showFilePicker) {
            ImportFilePicker { url in
                handleImportFile(url)
            }
        }
        .sheet(isPresented: $showImportPreview) {
            if let export = parsedExport {
                ImportPreviewView(
                    export: export,
                    importService: importService,
                    isPresented: $showImportPreview,
                    onImportComplete: {
                        refreshPendingAudiobooks()
                    }
                )
            }
        }
        .alert("Error", isPresented: $showError) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "An unknown error occurred.")
        }
        .confirmationDialog(
            "Restore from iCloud?",
            isPresented: $showRestoreConfirm,
            titleVisibility: .visible
        ) {
            Button("Preview Restore") {
                if let restoreCandidate {
                    performRestore(from: restoreCandidate)
                }
            }
            Button("Cancel", role: .cancel) { restoreCandidate = nil }
        } message: {
            Text("You'll see exactly what will change before anything is imported.")
        }
        .overlay {
            if isExporting || importService.isImporting || isBackingUp {
                ProgressOverlay(message: backupOverlayMessage)
            }
        }
    }

    // MARK: - Sections

    private var icloudBackupSection: some View {
        Section(header: Text("iCloud Backup").foregroundColor(MartianTheme.textSecondary)) {
            Toggle(isOn: $icloudBackupEnabled) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Back Up to iCloud")
                        .foregroundColor(MartianTheme.textPrimary)
                    Text("Daily backup of your library, progress, and subscriptions")
                        .font(MartianTheme.Typography.rowMeta)
                        .foregroundColor(MartianTheme.textSecondary)
                }
            }
            .tint(appAccent)
            .disabled(backupUnavailable)
            .onChange(of: icloudBackupEnabled) { _, isOn in
                if isOn { performBackupNow() }
            }
            .martianListRow()

            if backupUnavailable {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.icloud")
                        .foregroundColor(.yellow)
                    Text("Sign in to iCloud and turn on iCloud Drive to enable backups.")
                        .font(MartianTheme.Typography.rowMeta)
                        .foregroundColor(MartianTheme.textSecondary)
                }
                .martianListRow()
            }

            if icloudBackupEnabled && !backupUnavailable {
                Button {
                    performBackupNow()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.clockwise.icloud")
                            .font(.body.weight(.semibold))
                            .foregroundColor(appAccent)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Back Up Now")
                                .foregroundColor(isBackingUp ? MartianTheme.textSecondary : MartianTheme.textPrimary)
                            Text(lastBackupDescription)
                                .font(MartianTheme.Typography.rowMeta)
                                .foregroundColor(MartianTheme.textSecondary)
                        }
                    }
                }
                .disabled(isBackingUp)
                .martianListRow()

                if let backupStatusMessage {
                    Text(backupStatusMessage)
                        .font(MartianTheme.Typography.rowMeta)
                        .foregroundColor(MartianTheme.textSecondary)
                        .martianListRow()
                }

                if let latest = availableBackups.first {
                    Button {
                        restoreCandidate = latest
                        showRestoreConfirm = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.down.circle")
                                .font(.body.weight(.semibold))
                                .foregroundColor(appAccent)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Restore from iCloud")
                                    .foregroundColor(MartianTheme.textPrimary)
                                Text(restoreDescription(for: latest))
                                    .font(MartianTheme.Typography.rowMeta)
                                    .foregroundColor(MartianTheme.textSecondary)
                            }
                        }
                    }
                    .disabled(importService.isImporting)
                    .martianListRow()
                }
            }
        }
    }

    private var backupOverlayMessage: String {
        if isBackingUp { return "Backing up..." }
        if isExporting { return "Exporting..." }
        return "Importing..."
    }

    private var lastBackupDescription: String {
        guard lastBackupAt > 0 else { return "Not backed up yet" }
        let date = Date(timeIntervalSince1970: lastBackupAt)
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Last backup \(formatter.localizedString(for: date, relativeTo: Date()))"
    }

    private func restoreDescription(for snapshot: BackupSnapshot) -> String {
        let manifest = snapshot.manifest
        return "\(manifest.podcastCount) shows, \(manifest.audiobookCount) books — preview before restoring"
    }

    private var exportSection: some View {
        Section(header: Text("Export").foregroundColor(MartianTheme.textSecondary)) {
            Button {
                performExport()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundColor(appAccent)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Export Library Data")
                            .foregroundColor(isExporting ? MartianTheme.textSecondary : MartianTheme.textPrimary)
                        Text("Save all library data to a JSON file")
                            .font(MartianTheme.Typography.rowMeta)
                            .foregroundColor(MartianTheme.textSecondary)
                    }
                }
            }
            .disabled(isExporting)
            .martianListRow()

            Button {
                performOPMLExport()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.body.weight(.semibold))
                        .foregroundColor(appAccent)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Export Subscriptions")
                            .foregroundColor(isExporting ? MartianTheme.textSecondary : MartianTheme.textPrimary)
                        Text("Share your podcast list as OPML")
                            .font(MartianTheme.Typography.rowMeta)
                            .foregroundColor(MartianTheme.textSecondary)
                    }
                }
            }
            .disabled(isExporting)
            .martianListRow()
        }
    }

    private var importSection: some View {
        Section(header: Text("Import").foregroundColor(MartianTheme.textSecondary)) {
            Button {
                showFilePicker = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.body.weight(.semibold))
                        .foregroundColor(appAccent)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Import Library Data")
                            .foregroundColor(importService.isImporting ? MartianTheme.textSecondary : MartianTheme.textPrimary)
                        Text("Restore data from a JSON export file")
                            .font(MartianTheme.Typography.rowMeta)
                            .foregroundColor(MartianTheme.textSecondary)
                    }
                }
            }
            .disabled(importService.isImporting)
            .martianListRow()
        }
    }

    private var pendingSection: some View {
        Section(header: Text("Pending Files").foregroundColor(MartianTheme.textSecondary)) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.yellow)
                Text("\(pendingAudiobooks.count) Audiobook\(pendingAudiobooks.count == 1 ? "" : "s") Need File\(pendingAudiobooks.count == 1 ? "" : "s")")
                    .foregroundColor(MartianTheme.textPrimary)
            }
            .font(MartianTheme.Typography.rowMeta)
            .martianListRow()

            ForEach(pendingAudiobooks, id: \.objectID) { audiobook in
                PendingAudiobookRow(audiobook: audiobook) {
                    refreshPendingAudiobooks()
                }
            }
        }
    }

    private var infoSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("Exports playback progress, bookmarks, podcast subscriptions, and preferences.")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                Text("Does not include audio files. Re-import audio files first, then import your data to restore progress.")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                Text("iCloud backups keep the last \(ICloudBackupService.retentionCount) copies in your own iCloud Drive.")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
            }
            .padding(.vertical, 4)
            .martianListRow()
        }
    }

    // MARK: - Accent Color Helper

    @Environment(\.appAccent) private var appAccent

    // MARK: - Actions

    private func performExport() {
        isExporting = true
        // Clean up previous temp export file
        if let previousURL = exportedFileURL {
            try? FileManager.default.removeItem(at: previousURL)
            exportedFileURL = nil
        }
        Task {
            do {
                let url = try await DataExportService.exportToFile()
                exportedFileURL = url
                isExporting = false
                showShareSheet = true
            } catch {
                isExporting = false
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    /// Writes the subscription list to a temp OPML file and hands it to the
    /// share sheet, so the user chooses where it goes (another podcast app,
    /// Files, Mail) rather than having to dig it out of the backup folder.
    private func performOPMLExport() {
        isExporting = true
        // Clean up previous temp export file
        if let previousURL = exportedFileURL {
            try? FileManager.default.removeItem(at: previousURL)
            exportedFileURL = nil
        }
        Task {
            do {
                let url = try await DataExportService.exportSubscriptionsOPMLToFile()
                exportedFileURL = url
                isExporting = false
                showShareSheet = true
            } catch {
                isExporting = false
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    private func handleImportFile(_ url: URL) {
        Task {
            do {
                let export = try await importService.parseFile(at: url)
                parsedExport = export
                showImportPreview = true
            } catch {
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    // MARK: - iCloud Backup Actions

    /// Refreshes availability and the backup list. iCloud container resolution
    /// does file I/O, so it stays off the main thread; only the resulting state
    /// is published back.
    private func refreshBackupState() {
        Task.detached(priority: .utility) {
            let available = ICloudBackupService.isAvailable()
            let snapshots = available ? ICloudBackupService.listBackups() : []
            await MainActor.run {
                backupUnavailable = !available
                availableBackups = snapshots
            }
        }
    }

    private func performBackupNow() {
        guard !isBackingUp else { return }
        isBackingUp = true
        backupStatusMessage = nil

        Task {
            do {
                let manifest = try await ICloudBackupService.performBackup()
                lastBackupAt = manifest.createdAt.timeIntervalSince1970
                UserDefaults.standard.removeObject(forKey: AppPreferenceKey.icloudBackupLastErrorMessage)
                backupStatusMessage = nil
                isBackingUp = false
                refreshBackupState()
            } catch {
                isBackingUp = false
                UserDefaults.standard.set(
                    error.localizedDescription,
                    forKey: AppPreferenceKey.icloudBackupLastErrorMessage
                )
                // An unavailable-iCloud failure is expected state rather than a
                // fault, so it is shown inline instead of as an error alert.
                if let backupError = error as? ICloudBackupError, backupError == .iCloudUnavailable {
                    backupUnavailable = true
                    backupStatusMessage = backupError.localizedDescription
                } else {
                    errorMessage = error.localizedDescription
                    showError = true
                }
            }
        }
    }

    /// Loads a backup and hands it to the existing import preview, so restore
    /// reuses the same dry-run and merge path as file-based import.
    private func performRestore(from snapshot: BackupSnapshot) {
        Task {
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try ICloudBackupService.readLibraryData(from: snapshot)
                }.value

                let export = try importService.parseData(data)
                parsedExport = export
                showImportPreview = true
            } catch {
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    private func refreshPendingAudiobooks() {
        do {
            pendingAudiobooks = try DataImportService.fetchPendingAudiobooks(
                in: PersistenceController.shared.viewContext
            )
        } catch {
            logDataManagement.error("Failed to fetch pending audiobooks: \(error)")
        }
    }
}

// MARK: - Import Preview View

private struct ImportPreviewView: View {
    let export: AudaraExport
    @ObservedObject var importService: DataImportService
    @Binding var isPresented: Bool
    let onImportComplete: () -> Void

    @State private var preview: ImportPreview?
    @State private var isGenerating = true
    @State private var isImporting = false
    @State private var result: ImportResult?
    @State private var showResult = false
    @State private var errorMessage: String?
    @State private var showError = false

    var body: some View {
        NavigationView {
            ZStack {
                MartianTheme.backgroundGradient.ignoresSafeArea()

                if isGenerating {
                    VStack(spacing: 16) {
                        ProgressView()
                        Text("Analyzing import...")
                            .foregroundColor(MartianTheme.textSecondary)
                    }
                } else if let preview = preview {
                    previewContent(preview)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { isPresented = false }
                }
            }
        }
        .onAppear {
            Task {
                do {
                    preview = try await importService.generatePreview(for: export)
                    isGenerating = false
                } catch {
                    isGenerating = false
                    errorMessage = error.localizedDescription
                    showError = true
                }
            }
        }
        .alert("Error", isPresented: $showError) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "An unknown error occurred.")
        }

    }

    @ViewBuilder
    private func previewContent(_ preview: ImportPreview) -> some View {
        List {
            if let exportDate = export.exportDate as Date? {
                Section(header: Text("Export Info").foregroundColor(MartianTheme.textSecondary)) {
                    row(title: "Date", value: exportDate.formatted(date: .abbreviated, time: .shortened))
                    row(title: "App Version", value: export.appVersion)
                    row(title: "Schema", value: "v\(export.schemaVersion)")
                }
            }

            if preview.newPodcastCount > 0 || preview.mergedPodcastCount > 0 {
                Section(header: Text("Podcasts").foregroundColor(MartianTheme.textSecondary)) {
                    if preview.newPodcastCount > 0 {
                        row(title: "New", value: "\(preview.newPodcastCount)")
                    }
                    if preview.mergedPodcastCount > 0 {
                        row(title: "Merge with existing", value: "\(preview.mergedPodcastCount)")
                    }
                }
            }

            if preview.newAudiobookCount > 0 || preview.matchedAudiobookCount > 0 {
                Section(header: Text("Audiobooks").foregroundColor(MartianTheme.textSecondary)) {
                    if preview.newAudiobookCount > 0 {
                        row(title: "New (pending files)", value: "\(preview.newAudiobookCount)")
                    }
                    if preview.matchedAudiobookCount > 0 {
                        row(title: "Matched to existing", value: "\(preview.matchedAudiobookCount)")
                    }
                }

                // Audiobook match details
                if !preview.audiobookPreviews.isEmpty {
                    Section(header: Text("Audiobook Matching").foregroundColor(MartianTheme.textSecondary)) {
                        ForEach(preview.audiobookPreviews) { ab in
                            HStack {
                                Image(systemName: ab.matched ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundColor(ab.matched ? .green : .yellow)
                                    .font(.caption)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ab.title)
                                        .foregroundColor(MartianTheme.textPrimary)
                                        .font(.subheadline)
                                    if let author = ab.author {
                                        Text(author)
                                            .foregroundColor(MartianTheme.textSecondary)
                                            .font(MartianTheme.Typography.rowMeta)
                                    }
                                }
                                Spacer()
                                Text(ab.matched ? "Matched" : "Pending")
                                    .font(MartianTheme.Typography.rowMeta)
                                    .foregroundColor(ab.matched ? .green : .yellow)
                            }
                            .martianListRow()
                        }
                    }
                }
            }

            if preview.preferenceCount > 0 {
                Section(header: Text("Preferences").foregroundColor(MartianTheme.textSecondary)) {
                    row(title: "Settings to apply", value: "\(preview.preferenceCount)")
                }
            }

            if preview.playlistCount > 0 {
                Section(header: Text("Playlists").foregroundColor(MartianTheme.textSecondary)) {
                    row(title: "To import", value: "\(preview.playlistCount)")
                }
            }

            Section {
                Button {
                    performImport()
                } label: {
                    HStack {
                        Spacer()
                        if isImporting {
                            ProgressView()
                        } else {
                            Text("Import")
                                .fontWeight(.semibold)
                        }
                        Spacer()
                    }
                }
                .disabled(isImporting)
                .martianListRow()
            }
        }
        .martianListStyle()
        .alert("Import Complete", isPresented: $showResult) {
            Button("Done") {
                isPresented = false
                onImportComplete()
            }
        } message: {
            if let result = result {
                Text(importSummaryText(result))
            }
        }
    }

    private func row(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .foregroundColor(MartianTheme.textPrimary)
            Spacer()
            Text(value)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .martianListRow()
    }

    private func performImport() {
        isImporting = true
        Task {
            do {
                let importResult = try await importService.importData(export)
                result = importResult
                isImporting = false
                showResult = true
            } catch {
                isImporting = false
                // Surface import error to user
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    private func importSummaryText(_ result: ImportResult) -> String {
        var parts: [String] = []
        if result.podcastsImported > 0 {
            parts.append("\(result.podcastsImported) podcast\(result.podcastsImported == 1 ? "" : "s") imported")
        }
        if result.podcastsMerged > 0 {
            parts.append("\(result.podcastsMerged) podcast\(result.podcastsMerged == 1 ? "" : "s") merged")
        }
        if result.episodesImported > 0 {
            parts.append("\(result.episodesImported) episode\(result.episodesImported == 1 ? "" : "s") imported")
        }
        if result.audiobooksImported > 0 {
            parts.append("\(result.audiobooksImported) audiobook\(result.audiobooksImported == 1 ? "" : "s") imported")
        }
        if result.audiobooksMatched > 0 {
            parts.append("\(result.audiobooksMatched) audiobook\(result.audiobooksMatched == 1 ? "" : "s") matched")
        }
        if result.preferencesApplied > 0 {
            parts.append("\(result.preferencesApplied) preference\(result.preferencesApplied == 1 ? "" : "s") applied")
        }
        if result.pendingAudiobooks > 0 {
            parts.append("\(result.pendingAudiobooks) audiobook\(result.pendingAudiobooks == 1 ? "" : "s") pending file resolution")
        }
        if result.playlistsImported > 0 {
            parts.append("\(result.playlistsImported) playlist\(result.playlistsImported == 1 ? "" : "s") imported")
        }
        if result.playlistItemsSkipped > 0 {
            parts.append("\(result.playlistItemsSkipped) playlist item\(result.playlistItemsSkipped == 1 ? "" : "s") skipped")
        }
        return parts.isEmpty ? "No changes were made." : parts.joined(separator: ". ") + "."
    }
}

// MARK: - Pending Audiobook Row

private struct PendingAudiobookRow: View {
    let audiobook: Audiobook
    let onResolved: () -> Void

    @State private var isPickingFile = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(audiobook.title ?? "Unknown")
                    .foregroundColor(MartianTheme.textPrimary)
                if let author = audiobook.author {
                    Text(author)
                        .font(MartianTheme.Typography.rowMeta)
                        .foregroundColor(MartianTheme.textSecondary)
                }
            }
            Spacer()
            Button("Locate File") {
                isPickingFile = true
            }
            .font(MartianTheme.Typography.rowMeta)
            .buttonStyle(.borderless)
        }
        .sheet(isPresented: $isPickingFile) {
            LocateFilePicker { url in
                resolveAudiobook(url)
            }
        }
        .martianListRow()
    }

    private func resolveAudiobook(_ url: URL) {
        let context = PersistenceController.shared.viewContext
        audiobook.fileURL = url
        // Re-establish security-scoped bookmark
        if url.startAccessingSecurityScopedResource() {
            do {
                audiobook.securityBookmark = try url.bookmarkData()
            } catch {
                logDataManagement.error("Failed to create bookmark: \(error)")
            }
            url.stopAccessingSecurityScopedResource()
        }
        do {
            try context.save()
            onResolved()
        } catch {
            context.rollback()
            logDataManagement.error("Failed to save resolved audiobook: \(error)")
        }
    }
}

// MARK: - Share Sheet (non-DEBUG ActivityView)

private struct ShareSheetView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - File Pickers

private struct ImportFilePicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.json])
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}

private struct LocateFilePicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.audio])
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}

// MARK: - Progress Overlay

private struct ProgressOverlay: View {
    let message: String

    var body: some View {
        ZStack {
            Color.black.opacity(0.3)
                .ignoresSafeArea()
            VStack(spacing: 16) {
                ProgressView()
                    .scaleEffect(1.5)
                Text(message)
                    .foregroundColor(.white)
                    .font(.headline)
            }
            .padding(32)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color.black.opacity(0.7)))
        }
    }
}

// MARK: - Log

private let logDataManagement = Logger(subsystem: "com.audara.app", category: "DataManagementView")
