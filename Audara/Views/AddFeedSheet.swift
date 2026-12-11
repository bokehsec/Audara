//
//  AddFeedSheet.swift
//  Audara
//
//  Created on 2025-12-29.
//  TASK-304: Add Feed Sheet Implementation
//
//  Sheet for adding new podcast subscriptions via RSS feed URL
//

import SwiftUI
import UniformTypeIdentifiers

struct AddFeedSheet: View {

    @Environment(\.appAccent) private var appAccent

    @ObservedObject var viewModel: PodcastViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var isSubscribing = false
    @State private var showDocumentPicker = false
    @State private var isImportingOPML = false
    @State private var showOPMLPreview = false
    @State private var opmlItems: [OPMLImportItem] = []
    @State private var opmlFileName = ""
    @FocusState private var isFeedURLFocused: Bool

    var body: some View {
        NavigationStack {
            ZStack {
                // Background gradient
                MartianTheme.backgroundGradient
                    .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 24) {
                        // Icon
                        Image(systemName: "antenna.radiowaves.left.and.right.circle.fill")
                            .font(.system(size: 60))
                            .foregroundColor(appAccent)
                            .padding(.top, 20)

                        VStack(spacing: 12) {
                            Text("Add Podcast")
                                .font(.title2.weight(.bold))
                                .foregroundColor(MartianTheme.textPrimary)

                            Text("Enter the RSS feed URL of the podcast you want to subscribe to")
                                .font(.body)
                                .foregroundColor(MartianTheme.textSecondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 20)
                        }

                        // Feed URL input
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Feed URL")
                                .font(.headline)
                                .foregroundColor(MartianTheme.textPrimary)

                            TextField("https://example.com/feed.rss", text: $viewModel.feedURL)
                                .textFieldStyle(.roundedBorder)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .focused($isFeedURLFocused)
                                .submitLabel(.done)
                                .onSubmit {
                                    Task {
                                        await subscribeTapped()
                                    }
                                }

                            // Helpful examples
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Examples:")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(MartianTheme.textSecondary)

                                Group {
                                    Text("• The Daily: feeds.simplecast.com/54nAGcIl")
                                    Text("• 99% Invisible: 99percentinvisible.org/feed")
                                    Text("• The Vergecast: feeds.megaphone.fm/vergecast")
                                }
                                .font(.caption)
                                .foregroundColor(MartianTheme.textSecondary.opacity(0.7))
                            }
                            .padding(.top, 4)
                        }
                        .padding(.horizontal, 20)

                        // Subscribe button
                        Button {
                            Task {
                                await subscribeTapped()
                            }
                        } label: {
                            if isSubscribing {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .black))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 50)
                            } else {
                                Label("Subscribe", systemImage: "plus.circle.fill")
                                    .font(.headline)
                                    .foregroundColor(.black)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 50)
                            }
                        }
                        .background(appAccent)
                        .cornerRadius(12)
                        .padding(.horizontal, 20)
                        .disabled(viewModel.feedURL.isEmpty || isSubscribing)
                        .opacity(viewModel.feedURL.isEmpty ? 0.5 : 1.0)

                        // Divider
                        HStack {
                            Rectangle()
                                .fill(MartianTheme.separator)
                                .frame(height: 1)
                            Text("OR")
                                .font(.caption.weight(.medium))
                                .foregroundColor(MartianTheme.textSecondary)
                                .padding(.horizontal, 12)
                            Rectangle()
                                .fill(MartianTheme.separator)
                                .frame(height: 1)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)

                        // OPML Import button
                        Button {
                            showDocumentPicker = true
                        } label: {
                            if isImportingOPML {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: MartianTheme.textPrimary))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 50)
                            } else {
                                Label("Import OPML File", systemImage: "doc.text")
                                    .font(.headline)
                                    .foregroundColor(MartianTheme.textPrimary)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 50)
                            }
                        }
                        .background(MartianTheme.surface.opacity(0.9))
                        .cornerRadius(12)
                        .padding(.horizontal, 20)
                        .disabled(isImportingOPML)
                        .opacity(isImportingOPML ? 0.5 : 1.0)

                        // OPML help text
                        Text("Import podcast subscriptions from an OPML file exported from another podcast app")
                            .font(.caption)
                            .foregroundColor(MartianTheme.textSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                            .padding(.top, 4)

                        Spacer()
                    }
                }
            }
            .navigationTitle("Add Podcast")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundColor(appAccent)
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        viewModel.checkClipboard()
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                            .foregroundColor(appAccent)
                    }
                    .accessibilityLabel("Paste from clipboard")
                }
            }
            .onAppear {
                viewModel.loadPodcasts()

                if viewModel.startOPMLImport {
                    showDocumentPicker = true
                    viewModel.startOPMLImport = false
                }

                // Focus text field
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    isFeedURLFocused = true
                }
            }
            .fileImporter(
                isPresented: $showDocumentPicker,
                allowedContentTypes: [UTType.xml, UTType(filenameExtension: "opml") ?? .xml],
                allowsMultipleSelection: false
            ) { result in
                Task {
                    await handleFileImport(result)
                }
            }
        }
        .sheet(isPresented: $showOPMLPreview) {
            OPMLImportPreviewView(
                viewModel: viewModel,
                items: $opmlItems,
                fileName: opmlFileName
            )
        }
    }

    private func subscribeTapped() async {
        isFeedURLFocused = false
        isSubscribing = true

        await viewModel.subscribeToPodcast()

        isSubscribing = false

        // Dismiss if successful (viewModel will handle this via showAddFeedSheet)
        if !viewModel.showAddFeedSheet {
            dismiss()
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) async {
        isImportingOPML = true

        defer {
            isImportingOPML = false
        }

        do {
            guard let fileURL = try result.get().first else {
                return
            }

            // Start accessing the security-scoped resource
            guard fileURL.startAccessingSecurityScopedResource() else {
                viewModel.errorMessage = "Could not access the selected file"
                viewModel.showError = true
                return
            }

            defer {
                fileURL.stopAccessingSecurityScopedResource()
            }

            // Read the file data
            let data = try Data(contentsOf: fileURL)

            // Parse OPML for preview/selection
            let parser = OPMLParser()
            let feeds = try parser.parse(data)

            opmlFileName = fileURL.lastPathComponent
            opmlItems = feeds.map { feed in
                let isDuplicate = viewModel.podcasts.contains { $0.feedURL == feed.xmlUrl }
                return OPMLImportItem(feed: feed, isSelected: !isDuplicate, isDuplicate: isDuplicate)
            }

            showOPMLPreview = true
        } catch {
            viewModel.errorMessage = "Failed to read OPML file: \(error.localizedDescription)"
            viewModel.showError = true
        }
    }
}

// MARK: - OPML Preview

private struct OPMLImportItem: Identifiable {
    let id = UUID()
    let feed: OPMLFeed
    var isSelected: Bool
    let isDuplicate: Bool
}

private struct OPMLImportPreviewView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var appAccent
    @ObservedObject var viewModel: PodcastViewModel
    @Binding var items: [OPMLImportItem]
    let fileName: String
    @State private var isImporting = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                VStack(spacing: 6) {
                    Text("OPML Import")
                        .font(.title2.weight(.bold))
                        .foregroundColor(MartianTheme.textPrimary)
                    Text(fileName)
                        .font(.caption)
                        .foregroundColor(MartianTheme.textSecondary)
                }
                .padding(.top, 8)

                HStack {
                    Text("Found \(items.count) feeds")
                        .font(.caption)
                        .foregroundColor(MartianTheme.textSecondary)
                    Spacer()
                    if duplicateCount > 0 {
                        Text("\(duplicateCount) already subscribed")
                            .font(.caption)
                            .foregroundColor(MartianTheme.textSecondary)
                    }
                }
                .padding(.horizontal, 20)

                List {
                    ForEach($items) { $item in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.feed.title ?? item.feed.xmlUrl)
                                    .font(.body.weight(.semibold))
                                    .foregroundColor(MartianTheme.textPrimary)
                                    .lineLimit(2)
                                Text(item.feed.xmlUrl)
                                    .font(.caption)
                                    .foregroundColor(MartianTheme.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if item.isDuplicate {
                                Text("Subscribed")
                                    .font(.caption2.weight(.medium))
                                    .foregroundColor(MartianTheme.textSecondary)
                            } else {
                                Toggle("", isOn: $item.isSelected)
                                    .labelsHidden()
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
                .listStyle(.plain)

                HStack(spacing: 12) {
                    Button {
                        toggleSelection()
                    } label: {
                        Text(allSelectableSelected ? "Deselect All" : "Select All")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(appAccent)
                    }
                    .disabled(selectableCount == 0)
                    .opacity(selectableCount == 0 ? 0.5 : 1.0)

                    Spacer()

                    Button {
                        Task {
                            await importSelected()
                        }
                    } label: {
                        if isImporting {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: MartianTheme.textPrimary))
                                .frame(width: 28, height: 28)
                        } else {
                            Text("Import Selected (\(selectedCount))")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(selectedCount > 0 ? MartianTheme.textPrimary : MartianTheme.textSecondary)
                        }
                    }
                    .disabled(selectedCount == 0 || isImporting)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            .background(MartianTheme.backgroundGradient.ignoresSafeArea())
            .navigationTitle("Import OPML")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundColor(appAccent)
                }
            }
        }
    }

    private var selectedCount: Int {
        items.filter { $0.isSelected && !$0.isDuplicate }.count
    }

    private var duplicateCount: Int {
        items.filter { $0.isDuplicate }.count
    }

    private var selectableCount: Int {
        items.filter { !$0.isDuplicate }.count
    }

    private var allSelectableSelected: Bool {
        let selectable = items.filter { !$0.isDuplicate }
        return !selectable.isEmpty && selectable.allSatisfy { $0.isSelected }
    }

    private func toggleSelection() {
        let shouldSelect = !allSelectableSelected
        for index in items.indices {
            if !items[index].isDuplicate {
                items[index].isSelected = shouldSelect
            }
        }
    }

    private func importSelected() async {
        isImporting = true
        defer { isImporting = false }

        let feeds = items
            .filter { $0.isSelected && !$0.isDuplicate }
            .map { $0.feed }

        guard !feeds.isEmpty else { return }

        let result = await viewModel.importOPMLFeeds(feeds)
        if let result, result.imported > 0 {
            viewModel.showAddFeedSheet = false
            dismiss()
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Add Feed Sheet") {
    AddFeedSheet(viewModel: PodcastViewModel.preview)
}

#Preview("Add Feed Sheet - With URL") {
    let vm = PodcastViewModel.preview
    vm.feedURL = "https://feeds.simplecast.com/54nAGcIl"
    return AddFeedSheet(viewModel: vm)
}
#endif
