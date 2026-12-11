import SwiftUI

/// Sync status states for Watch audiobooks
enum WatchSyncStatus: Equatable, Hashable {
    case synced         // File is fully synced and available locally
    case syncing(Double) // File is currently syncing (with progress 0.0-1.0)
    case queued         // File is queued for sync
    case error(String?) // Sync encountered an error
    case notSynced      // File is not set to sync
    case partial        // Some segments synced, others not
    
    var displayText: String {
        switch self {
        case .synced:
            return "Synced"
        case .syncing(let progress):
            return "\(Int(progress * 100))%"
        case .queued:
            return "Queued"
        case .error(_):
            return "Error"
        case .notSynced:
            return "Remote"
        case .partial:
            return "Syncing"
        }
    }
    
    func color(accent: Color) -> Color {
        switch self {
        case .synced:
            return .green
        case .syncing(_):
            return accent
        case .queued:
            return .orange
        case .error(_):
            return .red
        case .notSynced:
            return .secondary
        case .partial:
            return .yellow
        }
    }
    
    var icon: String {
        switch self {
        case .synced:
            return "checkmark.circle.fill"
        case .syncing(_):
            return "arrow.triangle.2.circlepath"
        case .queued:
            return "clock.circle"
        case .error(_):
            return "exclamationmark.triangle.fill"
        case .notSynced:
            return "icloud"
        case .partial:
            return "checkmark.circle.badge.questionmark"
        }
    }
}

/// Compact sync status indicator for Watch library views
struct WatchSyncStatusChip: View {
    @Environment(\.appAccent) private var appAccent
    let status: WatchSyncStatus
    let showText: Bool
    
    init(status: WatchSyncStatus, showText: Bool = true) {
        self.status = status
        self.showText = showText
    }
    
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: status.icon)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(status.color(accent: appAccent))
            
            if showText {
                Text(status.displayText)
                    .font(.caption2)
                    .fontWeight(.medium)
                    .foregroundColor(status.color(accent: appAccent))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(status.color(accent: appAccent).opacity(0.15))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(status.color(accent: appAccent).opacity(0.3), lineWidth: 0.5)
        )
    }
}

/// Detailed sync status view for segments/chapters
struct WatchSyncDetailView: View {
    @Environment(\.appAccent) private var appAccent
    let segments: [WatchSyncSegmentStatus]
    
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Sync Status")
                .font(.caption2)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)
            
            ForEach(segments.indices, id: \.self) { index in
                let segment = segments[index]
                HStack(spacing: 6) {
                    Image(systemName: segment.status.icon)
                        .font(.system(size: 8))
                        .foregroundColor(segment.status.color(accent: appAccent))
                        .frame(width: 12)
                    
                    Text(segment.title)
                        .font(.caption2)
                        .lineLimit(1)
                    
                    Spacer()
                    
                    if case .syncing(let progress) = segment.status {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                            .frame(width: 30, height: 2)
                            .tint(appAccent)
                    } else {
                        WatchSyncStatusChip(status: segment.status, showText: false)
                    }
                }
                .padding(.vertical, 1)
            }
        }
        .padding(.horizontal, 4)
    }
}

/// Represents sync status for individual segments/chapters
struct WatchSyncSegmentStatus: Equatable, Hashable {
    let title: String
    let index: Int
    let status: WatchSyncStatus
    let fileSize: Int64?
    let isChapter: Bool
}

// MARK: - Preview Support

struct WatchSyncStatusChip_Previews: PreviewProvider {
    static var previews: some View {
        VStack(spacing: 8) {
            WatchSyncStatusChip(status: .synced)
            WatchSyncStatusChip(status: .syncing(0.65))
            WatchSyncStatusChip(status: .queued)
            WatchSyncStatusChip(status: .error("Network error"))
            WatchSyncStatusChip(status: .notSynced)
            WatchSyncStatusChip(status: .partial)
        }
        .padding()
        .previewLayout(.sizeThatFits)
    }
}
