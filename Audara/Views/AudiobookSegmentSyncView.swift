import SwiftUI
import CoreData

private struct SegmentRow: Identifiable {
    let id: Int  // segmentIndex (1-based for display)
    let title: String
    let state: String
    let progress: Double
    let error: String?
}

struct AudiobookSegmentSyncView: View {
    let audiobookId: UUID

    @State private var segments: [SegmentRow] = []
    @State private var title: String = "Audiobook"

    private var context: NSManagedObjectContext { PersistenceController.shared.viewContext }

    var body: some View {
        List {
            if !segments.isEmpty {
                Section(header: Text("Segments").foregroundColor(MartianTheme.textSecondary)) {
                    ForEach(segments) { segment in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(segment.id). \(segment.title)")
                                        .lineLimit(1)
                                    Text(segment.state.capitalized)
                                        .font(.caption)
                                        .foregroundColor(color(for: segment.state))
                                }
                                Spacer()
                                Text(String(format: "%.0f%%", segment.progress * 100))
                                    .foregroundColor(MartianTheme.textSecondary)
                            }
                            if let err = segment.error, !err.isEmpty {
                                Text(err)
                                    .font(.footnote)
                                    .foregroundColor(MartianTheme.statusError)
                            }
                        }
                        .martianListRow()
                    }
                }
            } else {
                Text("No segments found")
                    .foregroundColor(MartianTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .martianListRow()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .martianListStyle()
        .onAppear(perform: refresh)
    }

    private func refresh() {
        // Fetch audiobook for title
        let abReq = NSFetchRequest<Audiobook>(entityName: "Audiobook")
        abReq.predicate = NSPredicate(format: "id == %@", audiobookId as CVarArg)
        abReq.fetchLimit = 1
        if let ab = try? context.fetch(abReq).first {
            title = ab.title ?? "Audiobook"
        }

        // Fetch segments sorted by index
        let req = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
        req.predicate = NSPredicate(format: "audiobook.id == %@", audiobookId as CVarArg)
        req.sortDescriptors = [NSSortDescriptor(key: "segmentIndex", ascending: true)]
        if let results = try? context.fetch(req) {
            segments = results.enumerated().map { idx, obj in
                let index = (obj.value(forKey: "segmentIndex") as? Int32).map { Int($0) + 1 } ?? (idx + 1)
                let segTitle = (obj.value(forKey: "title") as? String) ?? "Segment \(index)"
                let syncState = obj.value(forKey: "watchSyncState") as? NSManagedObject
                let state = (syncState?.value(forKey: "state") as? String) ?? "idle"
                let progress = (syncState?.value(forKey: "progress") as? Double) ?? 0.0
                let err = syncState?.value(forKey: "lastError") as? String
                return SegmentRow(id: index, title: segTitle, state: state, progress: progress, error: err)
            }
        }
    }

    private func color(for state: String) -> Color {
        MartianTheme.statusColor(for: state)
    }
}
