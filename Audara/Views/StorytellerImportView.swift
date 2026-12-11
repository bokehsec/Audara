//
//  StorytellerImportView.swift
//  Audara
//
//  ST-06: pick one book from the connected Storyteller library and add it to Audara.
//  Browsing never creates library rows or changes reading status.
//

import OSLog
import SwiftUI

struct StorytellerImportView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var appAccent
    @StateObject private var viewModel = StorytellerImportViewModel()
    @ObservedObject private var coordinator = StorytellerImportCoordinator.shared
    @State private var cellularCandidate: StorytellerBook?

    /// Called after a book is committed so the library list refreshes.
    var onImported: () -> Void = {}

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.isConnected {
                    catalog
                } else {
                    notConnected
                }
            }
            .navigationTitle("From Storyteller")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task {
            if viewModel.isConnected && viewModel.books.isEmpty { await viewModel.reload() }
        }
        .onChange(of: coordinator.phases) { _, phases in
            if phases.values.contains(where: { if case .committed = $0 { return true } else { return false } }) {
                onImported()
            }
        }
        .confirmationDialog("Download using cellular data?", isPresented: Binding(
            get: { cellularCandidate != nil },
            set: { if !$0 { cellularCandidate = nil } }
        ), titleVisibility: .visible, presenting: cellularCandidate) { book in
            Button("Download Now") { addAndClose(book, allowCellular: true) }
            Button("Wait for Wi-Fi") { addAndClose(book, allowCellular: false) }
        } message: { book in
            Text(book.audiobook?.fileSize.map { "This download is about \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))." }
                 ?? "Audiobooks can be large downloads.")
        }
    }

    private var catalog: some View {
        let sections = viewModel.sections
        return List {
            Section {
                PageSearchBar(placeholder: "Search your Storyteller library", text: $viewModel.searchText)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            if let message = viewModel.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(MartianTheme.Typography.rowSubtitle)
                    .foregroundColor(MartianTheme.statusWarning)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            if !sections.reading.isEmpty {
                Section("Continue reading") { bookRows(sections.reading) }
            }
            if !sections.available.isEmpty {
                Section("Other audiobooks") { bookRows(sections.available) }
            }
            if !sections.finished.isEmpty {
                Section("Finished") { bookRows(sections.finished) }
            }
            if !sections.inAudara.isEmpty {
                Section("In Audara") { bookRows(sections.inAudara) }
            }

            if viewModel.isLoading {
                HStack { Spacer(); ProgressView("Loading library…"); Spacer() }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if sections.isEmpty && viewModel.errorMessage == nil {
                Text(viewModel.searchText.isEmpty ? "No audiobooks on this server." : "No audiobooks match your search.")
                    .font(MartianTheme.Typography.rowSubtitle)
                    .foregroundColor(MartianTheme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .martianListScaffold()
        .refreshable { await viewModel.reload() }
    }

    private func bookRows(_ books: [StorytellerBook]) -> some View {
        ForEach(books) { book in
            StorytellerBookRow(book: book, phase: viewModel.phase(for: book), accent: appAccent) {
                choose(book)
            }
            .martianSeparatorListRow()
        }
    }

    private var notConnected: some View {
        VStack(spacing: 16) {
            Image(systemName: "books.vertical")
                .font(.largeTitle)
                .foregroundColor(appAccent)
            Text("Connect to Storyteller")
                .font(MartianTheme.Typography.sectionTitle)
                .foregroundColor(MartianTheme.textPrimary)
            Text("Sign in to your Storyteller server to add its audiobooks to Audara.")
                .font(MartianTheme.Typography.rowSubtitle)
                .foregroundColor(MartianTheme.textSecondary)
                .multilineTextAlignment(.center)
            NavigationLink("Connect") {
                StorytellerSettingsView()
                    .onDisappear { Task { await viewModel.reload() } }
            }
            .buttonStyle(.martianPrimary)
            .tint(appAccent)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MartianTheme.background)
    }

    /// Tapping a book is the whole choice: start the import and close. Progress shows in
    /// the Audiobooks list. Books already added (or already downloading) just close the sheet.
    private func choose(_ book: StorytellerBook) {
        switch viewModel.phase(for: book) {
        case .some(.alreadyInLibrary), .some(.committed), .some(.preparing), .some(.downloading),
             .some(.verifying), .some(.importing):
            dismiss()
        default:
            if viewModel.needsCellularConfirmation {
                cellularCandidate = book
            } else {
                addAndClose(book, allowCellular: false)
            }
        }
    }

    private func addAndClose(_ book: StorytellerBook, allowCellular: Bool) {
        viewModel.add(book, allowCellular: allowCellular)
        dismiss()
    }
}

private struct StorytellerBookRow: View {
    let book: StorytellerBook
    let phase: StorytellerImportPhase?
    let accent: Color
    let onChoose: () -> Void

    var body: some View {
        Button(action: onChoose) {
            HStack(alignment: .center, spacing: MartianTheme.Layout.listRowHStackSpacing) {
                StorytellerCoverImage(bookID: book.uuid)
                VStack(alignment: .leading, spacing: MartianTheme.Layout.listRowTextVStackSpacing) {
                    MediaPrimaryTitleText(text: book.displayTitle)
                        .multilineTextAlignment(.leading)
                    if let author = book.authorLine {
                        MediaSecondaryIdentityText(text: author)
                    }
                    detailLine
                }
                .padding(.vertical, MartianTheme.Layout.listRowContentPadding)
                Spacer(minLength: 0)
                trailingMark
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .martianRowSurface(flushArtwork: true)
        .martianPlayedState(isImported)
        .accessibilityElement(children: .combine)
        .accessibilityHint(isImported ? "Already in your library." : "Adds this book to Audara.")
    }

    /// One line under the author: progress (bar + percent) or status, then duration.
    @ViewBuilder
    private var detailLine: some View {
        if let activity = activityText {
            MediaMetaText(text: activity, color: accent)
        } else if case .failed(let message) = phase {
            MediaMetaText(text: message, lineLimit: 2, color: MartianTheme.statusWarning)
        } else if let progress = inProgressFraction {
            HStack(alignment: .center, spacing: 10) {
                StorytellerProgressBar(fraction: progress, accent: accent)
                    .frame(maxWidth: 90)
                MediaMetaText(text: ["\(Int((progress * 100).rounded()))%", durationText].compactMap { $0 }.joined(separator: " · "))
                    .fixedSize()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(Int((progress * 100).rounded())) percent through in Storyteller")
        } else {
            let parts = [statusText, durationText].compactMap { $0 }
            if !parts.isEmpty { MediaMetaText(text: parts.joined(separator: " · ")) }
        }
    }

    @ViewBuilder
    private var trailingMark: some View {
        if isImported {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundColor(MartianTheme.statusSuccess)
                .accessibilityHidden(true)
        } else if phase?.isActive == true {
            ProgressView().controlSize(.small)
        }
    }

    private var inProgressFraction: Double? {
        guard !isImported, book.status?.name != StorytellerStatus.readName,
              let progress = book.listeningProgress, progress > 0, progress < 1 else { return nil }
        return progress
    }

    private var durationText: String? {
        guard let duration = book.audiobook?.duration, duration > 0 else { return nil }
        let hours = Int(duration) / 3600, minutes = (Int(duration) % 3600) / 60
        return hours > 0 ? "\(hours) hr \(minutes) min" : "\(max(minutes, 1)) min"
    }

    private var statusText: String? {
        if isImported { return "In Audara" }
        if book.status?.name == StorytellerStatus.readName { return "Finished" }
        return nil
    }

    private var isImported: Bool {
        switch phase {
        case .some(.alreadyInLibrary), .some(.committed): return true
        default: return false
        }
    }

    private var activityText: String? {
        switch phase {
        case .some(.preparing), .some(.downloading), .some(.verifying), .some(.importing):
            return "Adding to Audara…"
        default: return nil
        }
    }
}

/// Thin capsule bar matching the Audiobooks list's listening-progress style.
struct StorytellerProgressBar: View {
    let fraction: Double
    let accent: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(MartianTheme.separator.opacity(0.45))
                Capsule().fill(accent).frame(width: proxy.size.width * min(max(fraction, 0), 1))
            }
        }
        .frame(height: 6)
    }
}

@MainActor
final class StorytellerPickerCoverStore {
    static let shared = StorytellerPickerCoverStore()

    private let cache = NSCache<NSString, UIImage>()
    private let connection = StorytellerConnectionService()
    private let logger = Logger(subsystem: "com.audara.app", category: "storyteller-cover")

    func image(for bookID: String) async -> UIImage? {
        guard let connectionID = StorytellerAccountStore.shared.account?.connectionID else { return nil }
        let key = "\(connectionID):\(bookID)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        do {
            let client = try connection.makeClient()
            guard let data = try await client.cover(bookID: bookID) else { return nil }
            guard let image = UIImage(data: data) else {
                logger.error("Cover for \(bookID, privacy: .public) did not decode (\(data.count) bytes)")
                return nil
            }
            cache.setObject(image, forKey: key)
            return image
        } catch {
            if !(error is CancellationError) {
                logger.error("Cover for \(bookID, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
            return nil
        }
    }
}

/// Storyteller cover sized and clipped like `AudiobookRow` artwork, with the same placeholder.
struct StorytellerCoverImage: View {
    let bookID: String
    @Environment(\.screenClass) private var screenClass
    @State private var image: UIImage?

    var body: some View {
        let size = MartianTheme.Layout.listRowArtworkSize(for: screenClass)
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "book.fill")
                    .font(.title3.weight(.medium))
                    .foregroundColor(MartianTheme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MartianTheme.separator.opacity(0.3))
            }
        }
        .frame(width: size, height: size)
        .clipShape(MartianTheme.flushArtworkClipShape)
        .padding(MartianTheme.Layout.listRowArtworkPadding)
        .accessibilityHidden(true)
        .task(id: bookID) {
            image = nil
            let loaded = await StorytellerPickerCoverStore.shared.image(for: bookID)
            if !Task.isCancelled { image = loaded }
        }
    }
}

// MARK: - Library placeholder

/// Audiobooks-list row for a Storyteller book that is still being added. Tapping cancels
/// an active import or retries a failed one; failed rows can also be dismissed.
struct StorytellerPendingImportRow: View {
    let entry: StorytellerPendingImport
    let phase: StorytellerImportPhase?
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void
    @Environment(\.appAccent) private var appAccent
    @State private var confirmingCancel = false

    var body: some View {
        Button {
            if isActive { confirmingCancel = true } else { onRetry() }
        } label: {
            HStack(alignment: .center, spacing: MartianTheme.Layout.listRowHStackSpacing) {
                StorytellerCoverImage(bookID: entry.bookID)
                    .opacity(isActive ? 0.6 : 1)
                    .overlay { if isActive { progressRing } }
                VStack(alignment: .leading, spacing: MartianTheme.Layout.listRowTextVStackSpacing) {
                    MediaPrimaryTitleText(text: entry.title)
                        .multilineTextAlignment(.leading)
                    if let author = entry.author {
                        MediaSecondaryIdentityText(text: author)
                    }
                    MediaMetaText(text: statusText, lineLimit: 2,
                                  color: isActive ? appAccent : MartianTheme.statusWarning)
                }
                .padding(.vertical, MartianTheme.Layout.listRowContentPadding)
                Spacer(minLength: 0)
                if !isActive {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundColor(MartianTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .martianRowSurface(flushArtwork: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.title), \(statusText)")
        .accessibilityHint(isActive ? "Cancels adding this book." : "Tries again.")
        .confirmationDialog("Stop adding \u{201C}\(entry.title)\u{201D}?", isPresented: $confirmingCancel, titleVisibility: .visible) {
            Button("Stop Download", role: .destructive, action: onCancel)
            Button("Keep Downloading", role: .cancel) {}
        }
    }

    private var isActive: Bool { phase?.isActive == true }

    private var fraction: Double? {
        if case .downloading(let value) = phase, let value, value > 0 { return min(value, 1) }
        return nil
    }

    private var progressRing: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.35), lineWidth: 3)
            if let fraction {
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(appAccent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.25), value: fraction)
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(width: 30, height: 30)
    }

    private var statusText: String {
        switch phase {
        case .some(.preparing): return "Getting ready…"
        case .some(.downloading(let value)):
            if let value, value > 0 { return "Downloading \(Int(min(value, 1) * 100))%" }
            return "Waiting to download…"
        case .some(.verifying): return "Checking download…"
        case .some(.importing): return "Adding to library…"
        case .some(.failed(let message)): return message
        default: return "Waiting…"
        }
    }
}
