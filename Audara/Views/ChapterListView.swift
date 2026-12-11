import SwiftUI

struct ChapterListView: View {
    var viewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var appAccent

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.chapters.isEmpty {
                    emptyStateView
                } else {
                    chapterList
                }
            }
            .navigationTitle(viewModel.sectionNavigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .martianListStyle()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private var chapterList: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(Array(viewModel.chapters.enumerated()), id: \.element.timestamp) { index, chapter in
                    Button {
                        viewModel.jumpToChapter(index: index)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(chapter.title ?? "Chapter \(index + 1)")
                                    .font(MartianTheme.Typography.rowTitle)
                                    .foregroundColor(MartianTheme.textPrimary)
                                Text(viewModel.formatTime(chapter.timestamp))
                                    .font(MartianTheme.Typography.rowMeta)
                                    .foregroundColor(MartianTheme.textSecondary)
                                    .monospacedDigit()
                            }
                            Spacer()
                            if index == viewModel.currentChapterIndex {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.caption)
                                    .foregroundColor(appAccent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .martianRowSurface()
                        .contentShape(Rectangle())
                    }
                    .id(chapter.timestamp)
                    .accessibilityAddTraits(index == viewModel.currentChapterIndex ? .isSelected : [])
                    .buttonStyle(.plain)
                    .martianListRowInsetsRegular()
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                }
            }
            .martianListScaffold()
            .onAppear {
                guard viewModel.chapters.indices.contains(viewModel.currentChapterIndex) else { return }
                proxy.scrollTo(viewModel.chapters[viewModel.currentChapterIndex].timestamp, anchor: .center)
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 20) {
            Image(systemName: "list.number")
                .font(.system(size: 48))
                .foregroundColor(MartianTheme.textSecondary)
            Text("No Chapters")
                .font(MartianTheme.Typography.rowTitle)
                .foregroundColor(MartianTheme.textPrimary)
            Text("This audiobook does not contain chapter markers.")
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }
}
