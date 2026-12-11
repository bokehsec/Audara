import SwiftUI

/// A compact, read-only chip used to display active smart playlist rules
/// as a summary above the episode list.
///
/// Distinct from the interactive `FilterChip` in `EpisodeListView.swift`,
/// which supports tap actions, icons, and selection state.
///
/// v1 uses `LazyVGrid` for layout — no custom `FlowLayout` is introduced.
struct RuleChip: View {
    let label: String

    var body: some View {
        Text(label)
            .font(MartianTheme.Typography.chip)
            .foregroundColor(MartianTheme.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(MartianTheme.Fill.picker)
            )
            .fixedSize(horizontal: true, vertical: true)
    }
}

#Preview {
    VStack(alignment: .leading, spacing: 8) {
        RuleChip(label: "is New Episodes")
        RuleChip(label: "Last 60 Days")
        RuleChip(label: "is not Favorite Podcasts")
    }
    .padding()
    .background(MartianTheme.background)
}
