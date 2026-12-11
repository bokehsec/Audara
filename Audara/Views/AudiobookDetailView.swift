import SwiftUI

struct AudiobookDetailView: View {
    @ObservedObject var audiobook: Audiobook
    var playerViewModel: PlayerViewModel
    var presentationViewModel: PlayerPresentationViewModel
    /// Shown in the wide iPad layout's detail column beside the library, with its chapters,
    /// instead of as a sheet. The pane has no Done button and stays put when playback starts.
    var isPane = false

    @StateObject private var catalog = AudiobookCatalogViewModel()
    @State private var isPreparing = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var appAccent
    @Environment(\.screenClass) private var screenClass
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if isPane {
            detailContent
        } else {
            NavigationStack {
                detailContent
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button("Done") { dismiss() }
                        }
                    }
            }
        }
    }

    private var detailContent: some View {
        ScrollView {
            VStack(spacing: 24) {
                artworkSection
                metadataSection
                playButton
                statsSection
                if isPane { chaptersSection }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: isPane ? 600 : .infinity)
            .frame(maxWidth: .infinity)
        }
        .task(id: audiobook.objectID) { catalog.observe(audiobook, includeDetailCounts: true, includeChapters: isPane) }
        .navigationTitle("Audiobook")
        .navigationBarTitleDisplayMode(.inline)
        .screenLoadTiming("audiobookDetail")
        .martianListStyle()
    }

    // MARK: - Chapters (wide layout)

    @ViewBuilder
    private var chaptersSection: some View {
        if !catalog.chapters.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Chapters")
                    .font(MartianTheme.Typography.sectionTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(catalog.chapters) { chapter in
                        if chapter.id > 0 { Divider().padding(.leading, 16) }
                        chapterRow(chapter)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: MartianTheme.Layout.rowCornerRadius, style: .continuous)
                        .fill(MartianTheme.Fill.card)
                )
            }
            .accessibilityIdentifier("audiobookDetail.chapters")
        }
    }

    private func chapterRow(_ chapter: AudiobookCatalogViewModel.ChapterSummary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(chapter.id + 1)")
                .font(MartianTheme.Typography.rowMeta.monospacedDigit())
                .foregroundStyle(MartianTheme.textSecondary)
                .frame(minWidth: 24, alignment: .trailing)
            Text(chapter.title)
                .font(MartianTheme.Typography.rowMeta)
                .foregroundStyle(MartianTheme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(Self.clockString(chapter.startTime))
                .font(MartianTheme.Typography.rowMeta.monospacedDigit())
                .foregroundStyle(MartianTheme.textSecondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Chapter \(chapter.id + 1), \(chapter.title), starts at \(Self.clockString(chapter.startTime))")
    }

    private static func clockString(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    // MARK: - Artwork

    private var artworkSection: some View {
        let artworkKey = audiobook.objectID.uriRepresentation().absoluteString
        return Group {
            if let uiImage = ArtworkCache.shared.image(for: artworkKey, data: audiobook.artwork) {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 200, maxHeight: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .storytellerSourceBadge(catalog.snapshot.isFromStoryteller, size: 36, padding: 10)
                    .shadow(color: .black.opacity(0.25), radius: 16, x: 0, y: 8)
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(MartianTheme.separator.opacity(0.3))
                    .frame(width: 160, height: 160)
                    .overlay(
                        Image(systemName: "book.fill")
                            .font(.system(size: 48))
                            .foregroundColor(MartianTheme.textSecondary)
                    )
                    .storytellerSourceBadge(catalog.snapshot.isFromStoryteller, size: 36, padding: 10)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(catalog.snapshot.isFromStoryteller ? "Cover art, from Storyteller" : "Cover art")
    }

    // MARK: - Metadata

    private var metadataSection: some View {
        VStack(spacing: 6) {
            Text(audiobook.title ?? "Unknown Title")
                .font(MartianTheme.Typography.pageTitle)
                .foregroundColor(MartianTheme.textPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if let author = audiobook.author {
                Text(author)
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                    .multilineTextAlignment(.center)
            }

            if audiobook.duration > 0 {
                Text(formattedDuration)
                    .font(.caption)
                    .foregroundColor(MartianTheme.textSecondary)
            }
        }
    }

    private var playButton: some View {
        Button {
            guard !isPreparing, !playerViewModel.isLoading else { return }
            isPreparing = true
            Task { @MainActor in
                defer { isPreparing = false }
                if audiobook.shouldRestartCompletedPlayback || playerViewModel.currentPlayable?.playableId != audiobook.playableId {
                    guard await playerViewModel.loadFresh(audiobook, startFromBeginning: audiobook.shouldRestartCompletedPlayback) else { return }
                }
                if !playerViewModel.isPlaying { playerViewModel.play() }
                if isPane {
                    presentationViewModel.presentFullScreenPlayer()
                    return
                }
                dismiss()
                // Present only after the details sheet has finished dismissing (about 0.4 s);
                // presenting while it is still leaving animated the player from a half-laid-out state.
                try? await Task.sleep(for: .milliseconds(450))
                presentationViewModel.presentFullScreenPlayer()
            }
        } label: {
            HStack {
                if isPreparing { ProgressView() }
                else { Image(systemName: "play.fill") }
                Text(isPreparing ? "Preparing…" : (audiobook.hasCatalogResumePosition ? "Resume" : "Play"))
            }
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.martianPrimary)
        .disabled(isPreparing)
        .accessibilityLabel("\(audiobook.hasCatalogResumePosition ? "Resume" : "Play") \(audiobook.title ?? "Audiobook")")
        .accessibilityIdentifier("audiobookDetail.play")
    }

    // MARK: - Stats

    private var statsSection: some View {
        VStack(spacing: 0) {
            if audiobook.duration > 0 {
                progressRow
                Divider().padding(.horizontal, 16)
            }

            if catalog.snapshot.chapterCount > 0 {
                statRow(label: "Chapters", value: "\(catalog.snapshot.chapterCount)")
                Divider().padding(.horizontal, 16)
            }

            if catalog.snapshot.bookmarkCount > 0 {
                statRow(label: "Bookmarks", value: "\(catalog.snapshot.bookmarkCount)")
                Divider().padding(.horizontal, 16)
            }

            if let dateAdded = audiobook.dateAdded {
                statRow(label: "Added", value: dateAdded.formatted(date: .abbreviated, time: .omitted))
                Divider().padding(.horizontal, 16)
            }

            if audiobook.isCompleted {
                statRow(label: "Status", value: "Completed")
            }

            if FeatureFlags.watchSyncEnabled, let syncDetail = catalog.snapshot.syncDetail {
                Divider().padding(.horizontal, 16)
                statRow(label: "Watch Sync", value: syncDetail)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: MartianTheme.Layout.rowCornerRadius, style: .continuous)
                .fill(MartianTheme.Fill.card)
        )
    }

    private var progressRow: some View {
        let progress = audiobook.isCompleted ? 1 : (audiobook.duration.isFinite && audiobook.duration > 0 && audiobook.currentTime.isFinite ? min(max(audiobook.currentTime / audiobook.duration, 0), 1) : 0)
        let progressPercent = Int(progress * 100)

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Progress")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                Spacer()
                Text("\(progressPercent)" + "%")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                    .monospacedDigit()
            }
            ProgressView(value: progress)
                .tint(appAccent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func statRow(label: String, value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(label).foregroundStyle(MartianTheme.textSecondary)
                Spacer()
                Text(value).foregroundStyle(MartianTheme.textPrimary)
            }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 4) {
                Text(label).foregroundStyle(MartianTheme.textSecondary)
                Text(value).foregroundStyle(MartianTheme.textPrimary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(MartianTheme.Typography.rowMeta)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Helpers

    private var formattedDuration: String {
        guard audiobook.duration.isFinite, audiobook.duration > 0 else {
            return "—"
        }
        let total = Int(audiobook.duration)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }
}
