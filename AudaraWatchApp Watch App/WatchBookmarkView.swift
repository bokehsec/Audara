import SwiftUI

struct WatchBookmarkView: View {
    @Environment(\.appAccent) private var appAccent
    @ObservedObject var watchViewModel: WatchViewModel
    /// Read on demand for the bookmark position. Not observed: this page stays alive off-screen
    /// in the pager, and observing the audio manager redrew it on every playback tick.
    let audioManager: WatchAudioManager
    /// When set, tapping a bookmark seeks and calls this to navigate to the player tab.
    var onSeek: (() -> Void)? = nil

    @State private var showingCreateBookmark = false

    var body: some View {
        List {
            Section {
                Button(action: { showingCreateBookmark = true }) {
                    HStack {
                        Image(systemName: "plus.circle.fill").foregroundColor(appAccent)
                        Text("Add Bookmark").foregroundColor(appAccent)
                    }
                }
                .buttonStyle(.plain)
            }

            if !watchViewModel.recentPositions.isEmpty {
                Section {
                    ForEach(watchViewModel.recentPositions) { bookmark in
                        BookmarkRowView(bookmark: bookmark, isAuto: true) {
                            watchViewModel.seek(to: bookmark.position)
                            onSeek?()
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            watchViewModel.deleteRecentPosition(watchViewModel.recentPositions[index])
                        }
                    }
                } header: {
                    Text("Recent Positions")
                } footer: {
                    Text("Auto-saved before you last moved the position.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }

            if let bookmarks = watchViewModel.currentAudiobook?.bookmarks, !bookmarks.isEmpty {
                Section("Bookmarks") {
                    ForEach(bookmarks) { bookmark in
                        BookmarkRowView(bookmark: bookmark) {
                            watchViewModel.seek(to: bookmark.position)
                            onSeek?()
                        }
                    }
                }
            } else {
                Section("Bookmarks") {
                    Text("No bookmarks yet").foregroundColor(.secondary).padding()
                }
            }
        }
        .onAppear { watchViewModel.refreshRecentPositions() }
        .sheet(isPresented: $showingCreateBookmark) {
            NavigationStack {
                CreateBookmarkView(
                    watchViewModel: watchViewModel,
                    audioManager: audioManager,
                    currentTime: currentTime
                )
            }
        }
    }

    private var currentTime: Double {
        // Use audio manager's currentTime if it's loaded, otherwise use ViewModel progress
        return audioManager.currentTime > 0 ? audioManager.currentTime : watchViewModel.playbackClock.progress * max(1, watchViewModel.duration)
    }
}

private struct BookmarkRowView: View {
    @Environment(\.appAccent) private var appAccent
    let bookmark: WatchBookmark
    var isAuto: Bool = false
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if isAuto {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Text(bookmark.title)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                }

                if !bookmark.note.isEmpty {
                    Text(bookmark.note)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }

                HStack {
                    Text(formatTime(bookmark.position))
                        .font(.system(size: 11))
                        .foregroundColor(isAuto ? .secondary : appAccent)
                    Spacer()
                    Text(formatDate(bookmark.createdDate))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }

    private func formatTime(_ time: Double) -> String {
        let hours = Int(time) / 3600
        let minutes = Int(time) / 60 % 60
        let seconds = Int(time) % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }
}

private struct CreateBookmarkView: View {
    @Environment(\.appAccent) private var appAccent
    @ObservedObject var watchViewModel: WatchViewModel
    @ObservedObject var audioManager: WatchAudioManager
    let currentTime: Double

    @Environment(\.dismiss) private var dismiss
    @State private var title: String = ""

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label("New Bookmark", systemImage: "bookmark.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(appAccent)

                    Text(formatTime(currentTime))
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .minimumScaleFactor(0.85)
                        .lineLimit(1)

                    if let chapterTitle = currentChapterTitle {
                        Text(chapterTitle)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.vertical, 4)
            }

            Section("Title") {
                TextField("Bookmark title", text: $title)

                if let chapterTitle = currentChapterTitle,
                   normalized(title) != normalized(chapterTitle) {
                    Button("Use Chapter Title") {
                        title = chapterTitle
                    }
                }

                if normalized(title) != normalized(defaultTimeTitle) {
                    Button("Use Time Label") {
                        title = defaultTimeTitle
                    }
                    .foregroundColor(.secondary)
                }
            }

            Section {
                Button(action: createBookmark) {
                    Label("Save Bookmark", systemImage: "plus.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(appAccent)
                .disabled(trimmedTitle.isEmpty)
            }
        }
        .navigationTitle("New Bookmark")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { setDefaultTitle() }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
        }
    }

    private func setDefaultTitle() {
        title = currentChapterTitle ?? defaultTimeTitle
    }

    private func createBookmark() {
        watchViewModel.createBookmark(
            title: trimmedTitle,
            note: "",
            position: currentTime
        )
        dismiss()
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var defaultTimeTitle: String {
        "Bookmark at \(formatTime(currentTime))"
    }

    private var currentChapterTitle: String? {
        guard let chapters = watchViewModel.currentAudiobook?.chapters else { return nil }
        return chapters
            .filter { $0.startTime <= currentTime }
            .max { $0.startTime < $1.startTime }?
            .title
    }

    private func normalized(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .localizedLowercase
    }

    private func formatTime(_ time: Double) -> String {
        let hours = Int(time) / 3600
        let minutes = Int(time) / 60 % 60
        let seconds = Int(time) % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }
}
