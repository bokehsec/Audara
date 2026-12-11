import SwiftUI

struct BookmarkListView: View {
    var viewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var appAccent

    @State private var showAddBookmark = false
    @State private var bookmarkTitle = ""

    var body: some View {
        NavigationStack {
            VStack {
                if viewModel.bookmarks.isEmpty {
                    emptyStateView
                } else {
                    bookmarksList
                }
            }
            .navigationTitle("Bookmarks")
            .navigationBarTitleDisplayMode(.inline)
            .martianListStyle()
            // The list is only reloaded while this sheet is open (see PlayerViewModel auto-bookmark writes).
            .onAppear { viewModel.loadBookmarks() }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        bookmarkTitle = defaultBookmarkTitle
                        showAddBookmark = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add bookmark")
                }
            }
            .alert("Add Bookmark", isPresented: $showAddBookmark) {
                TextField("Bookmark title", text: $bookmarkTitle)
                Button("Cancel", role: .cancel) { }
                Button("Add") {
                    addBookmark()
                }
            } message: {
                Text("Create a bookmark at \(viewModel.formattedCurrentTime)")
            }
        }
    }

    private var defaultBookmarkTitle: String {
        "Bookmark at \(viewModel.formattedCurrentTime)"
    }

    private var emptyStateView: some View {
        VStack(spacing: 20) {
            Image(systemName: "bookmark")
                .font(.system(size: 48))
                .foregroundColor(MartianTheme.textSecondary)

            Text("No Bookmarks")
                .font(.title2)
                .foregroundColor(MartianTheme.textSecondary)

            Text("Tap + to add a bookmark at the current position")
                .font(.body)
                .foregroundColor(MartianTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }

    private var manualBookmarks: [BookmarkRecord] {
        viewModel.bookmarks.filter { !$0.isAutoBookmark }
    }

    /// Auto-saved recovery points, newest first (most recent position at the top).
    private var recentPositions: [BookmarkRecord] {
        viewModel.bookmarks
            .filter { $0.isAutoBookmark }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private var bookmarksList: some View {
        List {
            if !recentPositions.isEmpty {
                Section {
                    ForEach(recentPositions, id: \.id) { bookmark in
                        PlayerBookmarkRowView(bookmark: bookmark, viewModel: viewModel)
                            .martianListRow()
                    }
                    .onDelete(perform: deleteRecentPositions)
                } header: {
                    Text("Recent Positions")
                } footer: {
                    Text("Automatically saved before you last moved the position.")
                        .font(.caption)
                        .foregroundColor(MartianTheme.textSecondary)
                }
            }

            Section {
                if manualBookmarks.isEmpty {
                    Text("No bookmarks yet. Tap + to add one at the current position.")
                        .font(.caption)
                        .foregroundColor(MartianTheme.textSecondary)
                        .martianListRow()
                } else {
                    ForEach(manualBookmarks, id: \.id) { bookmark in
                        PlayerBookmarkRowView(bookmark: bookmark, viewModel: viewModel)
                            .martianListRow()
                    }
                    .onDelete(perform: deleteManualBookmarks)
                }
            } header: {
                if !recentPositions.isEmpty {
                    Text("Bookmarks")
                }
            }
        }
        .martianListStyle()
    }

    private func addBookmark() {
        let title = bookmarkTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }

        viewModel.addBookmark(title: title)
        bookmarkTitle = ""
    }

    private func deleteManualBookmarks(at offsets: IndexSet) {
        // Map offsets within the manual-only list back to the view model's full bookmark array.
        let ids = offsets.map { manualBookmarks[$0].id }
        for id in ids {
            viewModel.deleteBookmark(id: id)
        }
    }

    private func deleteRecentPositions(at offsets: IndexSet) {
        let ids = offsets.map { recentPositions[$0].id }
        for id in ids {
            viewModel.deleteBookmark(id: id)
        }
    }
}

private struct PlayerBookmarkRowView: View {
    let bookmark: BookmarkRecord
    var viewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var appAccent

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    var body: some View {
        HStack {
            Image(systemName: bookmark.isAutoBookmark ? "clock.arrow.circlepath" : "bookmark")
                .foregroundColor(bookmark.isAutoBookmark ? MartianTheme.textSecondary : appAccent)
                .font(.body)

            VStack(alignment: .leading, spacing: 4) {
                // The time already sits at the trailing edge; keep it out of the title.
                Text(BookmarkDisplay.title(bookmark.title))
                    .font(.headline)
                    .lineLimit(1)

                if bookmark.isAutoBookmark {
                    Text("Saved \(Self.relativeFormatter.localizedString(for: bookmark.createdAt, relativeTo: Date()))")
                        .font(.caption)
                        .foregroundColor(MartianTheme.textSecondary)
                } else {
                    Text("Created \(Self.relativeFormatter.localizedString(for: bookmark.createdAt, relativeTo: Date()))")
                        .font(.caption)
                        .foregroundColor(MartianTheme.textSecondary)
                }
            }

            Spacer()

            Text(formatTime(bookmark.timestamp))
                .font(.subheadline)
                .foregroundColor(appAccent)
                .padding(.trailing, 8)

            Button {
                viewModel.jumpToBookmark(bookmark)
                dismiss()
            } label: {
                Image(systemName: "play.fill")
                    .foregroundColor(appAccent)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Jump to bookmark at \(formatTime(bookmark.timestamp))")
        }
        .padding(.vertical, 4)
    }

    private func formatTime(_ timeInterval: TimeInterval) -> String {
        let hours = Int(timeInterval) / 3600
        let minutes = Int(timeInterval) / 60 % 60
        let seconds = Int(timeInterval) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }
}

/// Pure text rules for bookmark rows, kept separate so they are testable.
enum BookmarkDisplay {
    /// A stored title often ends with its own timestamp ("Last Played – 0:55", "Bookmark at 0:55").
    /// The row shows the time once, on the right, so strip a trailing time from the title.
    static func title(_ stored: String?) -> String {
        let trimmed = stored?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "Bookmark" }
        let stripped = trimmed.replacingOccurrences(
            of: #"\s+(?:–|—|-|@|at)\s+\d{1,2}(?::\d{2}){1,2}$"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty ? "Bookmark" : stripped
    }
}
