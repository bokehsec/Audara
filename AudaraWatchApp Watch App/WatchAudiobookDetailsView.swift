import SwiftUI

struct WatchAudiobookDetailsView: View {
    let audiobook: WatchAudiobook
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section(header: Text("Book")) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(cleanTitle)
                        .font(.headline)
                        .lineLimit(2)
                    if let author = audiobook.author, !author.isEmpty {
                        Text(author)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
            }

            Section(header: Text("Details")) {
                HStack {
                    Text("Duration")
                    Spacer()
                    Text(formatTime(audiobook.duration))
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text("Chapters")
                    Spacer()
                    Text("\(audiobook.chapters.count)")
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text("Bookmarks")
                    Spacer()
                    Text("\(audiobook.bookmarks.count)")
                        .foregroundColor(.secondary)
                }
                if audiobook.hasSegments {
                    HStack {
                        Text("Segments")
                        Spacer()
                        Text("\(audiobook.segments.count)")
                            .foregroundColor(.secondary)
                    }
                }
                if let dateAdded = audiobook.dateAdded {
                    HStack {
                        Text("Added")
                        Spacer()
                        Text(shortDate(dateAdded))
                            .foregroundColor(.secondary)
                    }
                }
                if let last = audiobook.lastPlayedDate {
                    HStack {
                        Text("Last Played")
                        Spacer()
                        Text(shortDate(last))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
        }
    }

    private func formatTime(_ time: Double) -> String {
        let total = Int(time)
        let hours = total / 3600
        let minutes = (total / 60) % 60
        let seconds = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }

    private func shortDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: date)
    }

    private var cleanTitle: String {
        let raw = audiobook.title ?? "Untitled"
        if let r = raw.range(of: "\\s-\\sSegment\\s\\d+$", options: [.regularExpression]) {
            return String(raw[..<r.lowerBound])
        }
        return raw
    }
}
