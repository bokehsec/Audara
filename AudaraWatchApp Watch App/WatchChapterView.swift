import SwiftUI
import Combine

struct WatchChapterView: View {
    @ObservedObject var watchViewModel: WatchViewModel
    /// Read on demand, not observed: this page stays alive off-screen in the pager, and
    /// observing the audio manager redrew it on every playback tick.
    let audioManager: WatchAudioManager
    let onDone: () -> Void
    let onBack: (() -> Void)?
    let onSwipeBack: (() -> Void)?
    let showHeader: Bool
    
    @State private var syncStatusCancellable: AnyCancellable?
    @State private var segmentStatuses: [WatchSyncSegmentStatus] = []
    /// Pre-computed sync statuses keyed by chapter index (for chapters) or segment index (for segments).
    /// Populated once in loadSyncStatuses() so the view body never calls FileManager.
    @State private var precomputedChapterStatuses: [Int: WatchSyncStatus] = [:]
    @State private var precomputedSegmentStatuses: [Int: WatchSyncStatus] = [:]
    /// Bumped when local playback moves to another segment so the "current" highlight refreshes
    /// without observing the per-tick audio manager.
    @State private var localSegmentIndex = 0

    init(
        watchViewModel: WatchViewModel,
        audioManager: WatchAudioManager,
        onDone: @escaping () -> Void = {},
        onBack: (() -> Void)? = nil,
        onSwipeBack: (() -> Void)? = nil,
        showHeader: Bool = false
    ) {
        self.watchViewModel = watchViewModel
        self.audioManager = audioManager
        self.onDone = onDone
        self.onBack = onBack
        self.onSwipeBack = onSwipeBack
        self.showHeader = showHeader
    }

    var body: some View {
        let list = List {
            if let chapters = watchViewModel.currentAudiobook?.chapters, !chapters.isEmpty {
                // Show chapters if available
                ForEach(chapters.indices, id: \.self) { index in
                    let chapter = chapters[index]
                    ChapterRowView(
                        chapter: chapter,
                        chapterIndex: index,
                        isCurrentChapter: watchViewModel.currentChapterIndex == index,
                        syncStatus: syncStatusForChapter(chapter),
                        onTap: { select(chapter) }
                    )
                }
            } else if let segments = watchViewModel.currentAudiobook?.segments, !segments.isEmpty {
                // Show segments if no chapters but segments exist
                ForEach(segments) { segment in
                    SegmentRowView(
                        segment: segment,
                        isCurrentSegment: isCurrentSegment(segment),
                        displayStart: segmentDisplayStart(segment),
                        displayDuration: segmentDisplayDuration(segment),
                        syncStatus: syncStatusForSegment(segment),
                        onTap: { selectSegment(segment) }
                    )
                }
            } else {
                Text("No chapters or segments available")
                    .foregroundColor(.secondary)
                    .padding()
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 20, coordinateSpace: .local)
                .onEnded { value in
                    let threshold = WKInterfaceDevice.current().screenBounds.width * 0.3
                    guard abs(value.translation.width) > abs(value.translation.height),
                          value.translation.width > threshold else { return }
                    onSwipeBack?()
                }
        )

        Group {
            if showHeader, let onBack = onBack {
                VStack(spacing: 8) {
                    // Consistent header with back arrow (returns to Sources)
                    HStack(alignment: .center) {
                        Button(action: { onBack() }) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .medium))
                        }
                        .buttonStyle(.plain)
                        .tint(.primary)
                        .accessibilityLabel("Back to menu")

                        Spacer()

                        Text(displayTitle())
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 2)

                    list
                }
            } else {
                list
            }
        }
        .onReceive(audioManager.$currentSegmentIndex.removeDuplicates()) { localSegmentIndex = $0 }
        .onAppear {
            loadSyncStatuses()
            setupSyncStatusObserver()

            // Debug logging for chapter/segment display
            if let audiobook = watchViewModel.currentAudiobook {
                #if DEBUG
                print("⌚ WatchChapterView displaying: \(audiobook.chapters.count) chapters, \(audiobook.segments.count) segments")
                #endif
                #if DEBUG
                print("⌚ Current chapter index: \(watchViewModel.currentChapterIndex)")
                #endif
                if !audiobook.chapters.isEmpty {
                    #if DEBUG
                    print("⌚ Showing chapters: \(audiobook.chapters.map { $0.title }.prefix(3))")
                    #endif
                    if watchViewModel.currentChapterIndex < audiobook.chapters.count {
                        let currentChapter = audiobook.chapters[watchViewModel.currentChapterIndex]
                        #if DEBUG
                        print("⌚ Current chapter: \(currentChapter.title) at index \(watchViewModel.currentChapterIndex)")
                        #endif
                    }
                } else if !audiobook.segments.isEmpty {
                    let sampleNames = audiobook.segments.prefix(3).map { segment -> String in
                        if segment.isChapterBased, let chapterTitle = segment.chapterTitle, !chapterTitle.isEmpty {
                            return chapterTitle
                        }
                        return segment.title ?? "Segment \(segment.segmentIndex)"
                    }
                    #if DEBUG
                    print("⌚ Showing segments: \(sampleNames)")
                    #endif
                } else {
                    #if DEBUG
                    print("⌚ No chapters or segments to display")
                    #endif
                }
            }
        }
        .onDisappear {
            syncStatusCancellable?.cancel()
        }
    }

    private func displayTitle() -> String {
        guard let audiobook = watchViewModel.currentAudiobook else { return "Navigation" }

        // Check what we're actually displaying
        if !audiobook.chapters.isEmpty {
            // We have chapters and are showing them
            return "Chapters"
        } else if !audiobook.segments.isEmpty {
            // No chapters, but we have segments to show
            return "Segments"
        } else {
            // No content available
            return "Navigation"
        }
    }

    private func chapterIndex(_ chapter: WatchChapter) -> Int {
        guard let chapters = watchViewModel.currentAudiobook?.chapters else { return -1 }
        return chapters.firstIndex(where: { $0.id == chapter.id }) ?? -1
    }

    private func select(_ chapter: WatchChapter) {
        let idx = chapterIndex(chapter)
        watchViewModel.currentChapterIndex = idx
        // Seek to chapter start using VM so it routes local/remote correctly
        watchViewModel.seek(to: chapter.startTime)
        onDone()
    }

    private func isCurrentSegment(_ segment: WatchAudioSegment) -> Bool {
        // Compute robust time range even when start/duration are zero in metadata
        _ = localSegmentIndex // dependency: re-evaluate when the local segment changes
        let currentTime = watchViewModel.mode == .local ?
            audioManager.currentTime :
            max(0, min(1, watchViewModel.playbackClock.progress)) * max(1, watchViewModel.duration)

        let start = segmentDisplayStart(segment)
        let dur = segmentDisplayDuration(segment)
        return currentTime >= start && currentTime < (start + max(0.1, dur))
    }

    private func segmentDisplayStart(_ segment: WatchAudioSegment) -> Double {
        if segment.startTime > 0 { return segment.startTime }
        // Fallback: derive from audiobook's total duration to avoid 0-duration UI
        let total = max(1.0, watchViewModel.currentAudiobook?.duration ?? 0)
        let count = Double(watchViewModel.currentAudiobook?.segments.count ?? 0)
        guard count > 0 else { return 0 }
        let avg = total / count
        // segmentIndex is zero-based
        return avg * Double(segment.segmentIndex)
    }

    private func segmentDisplayDuration(_ segment: WatchAudioSegment) -> Double {
        if segment.duration > 0 { return segment.duration }
        let total = max(1.0, watchViewModel.currentAudiobook?.duration ?? 0)
        let count = Double(watchViewModel.currentAudiobook?.segments.count ?? 0)
        guard count > 0 else { return 0 }
        return total / count
    }

    private func selectSegment(_ segment: WatchAudioSegment) {
        // Seek to segment start (using derived global start when metadata has 0)
        let start = segmentDisplayStart(segment)
        watchViewModel.seek(to: start)
        onDone()
    }
    
    // MARK: - Sync Status Management
    
    private func loadSyncStatuses() {
        guard let audiobook = watchViewModel.currentAudiobook else {
            segmentStatuses = []
            precomputedChapterStatuses = [:]
            precomputedSegmentStatuses = [:]
            return
        }

        // Load sync statuses from watch view model
        if let localItem = watchViewModel.loadLocalItems().first(where: { $0.id == audiobook.id }) {
            segmentStatuses = localItem.segmentStatuses
        } else {
            // For remote audiobooks, compute segment statuses from manifests
            segmentStatuses = watchViewModel.computeSegmentSyncStatuses(for: audiobook.id)
        }

        // Pre-compute chapter sync statuses to avoid FileManager calls in view body
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let monolithicFile = docs.appendingPathComponent("\(audiobook.id.uuidString).m4a")
        let hasMonolithic = FileManager.default.fileExists(atPath: monolithicFile.path)

        var chapterStatuses: [Int: WatchSyncStatus] = [:]
        for (index, chapter) in audiobook.chapters.enumerated() {
            if let status = segmentStatuses.first(where: { $0.index == index && $0.isChapter }) {
                chapterStatuses[index] = status.status
            } else if hasMonolithic {
                chapterStatuses[index] = .synced
            } else {
                let segmentFile = docs.appendingPathComponent("\(audiobook.id.uuidString)_segment_\(index).m4a")
                chapterStatuses[index] = FileManager.default.fileExists(atPath: segmentFile.path) ? .synced : .notSynced
            }
        }
        precomputedChapterStatuses = chapterStatuses

        var segmentStatusesMap: [Int: WatchSyncStatus] = [:]
        for segment in audiobook.segments {
            if let status = segmentStatuses.first(where: { $0.index == segment.segmentIndex }) {
                segmentStatusesMap[segment.segmentIndex] = status.status
            } else {
                let segmentFile = docs.appendingPathComponent("\(audiobook.id.uuidString)_segment_\(segment.segmentIndex).m4a")
                segmentStatusesMap[segment.segmentIndex] = FileManager.default.fileExists(atPath: segmentFile.path) ? .synced : .notSynced
            }
        }
        precomputedSegmentStatuses = segmentStatusesMap
    }
    
    private func setupSyncStatusObserver() {
        syncStatusCancellable = NotificationCenter.default
            .publisher(for: .watchSyncStatusChanged)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                loadSyncStatuses()
            }
    }
    
    private func syncStatusForChapter(_ chapter: WatchChapter) -> WatchSyncStatus {
        let idx = chapterIndex(chapter)
        return precomputedChapterStatuses[idx] ?? .notSynced
    }
    
    private func syncStatusForSegment(_ segment: WatchAudioSegment) -> WatchSyncStatus {
        return precomputedSegmentStatuses[segment.segmentIndex] ?? .notSynced
    }
}

private struct ChapterRowView: View {
    @Environment(\.appAccent) private var appAccent
    let chapter: WatchChapter
    let chapterIndex: Int
    let isCurrentChapter: Bool
    let syncStatus: WatchSyncStatus
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(formattedChapterTitle())
                        .font(.body.weight(isCurrentChapter ? .bold : .regular))
                        .foregroundColor(isCurrentChapter ? appAccent : .primary)
                        .lineLimit(2)

                    Spacer()
                    
                    HStack(spacing: 4) {
                        // Sync status indicator
                        WatchSyncStatusChip(status: syncStatus, showText: false)
                            .scaleEffect(0.8)
                        
                        if isCurrentChapter {
                            Image(systemName: "speaker.wave.2")
                                .font(.caption)
                                .foregroundColor(appAccent)
                        }
                    }
                }

                Text(formatTime(chapter.startTime))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }
    
    private func formattedChapterTitle() -> String {
        if !chapter.title.isEmpty {
            return chapter.title
        }
        // Show just the segment number with zero padding
        return String(format: "%03d", chapterIndex + 1)
    }
    
    private func formatTime(_ time: Double) -> String {
        let hours = Int(time) / 3600
        let minutes = Int(time) / 60 % 60
        let seconds = Int(time) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }
}

private struct SegmentRowView: View {
    @Environment(\.appAccent) private var appAccent
    let segment: WatchAudioSegment
    let isCurrentSegment: Bool
    let displayStart: Double
    let displayDuration: Double
    let syncStatus: WatchSyncStatus
    let onTap: () -> Void

    private var displayName: String {
        if segment.isChapterBased, let chapterTitle = segment.chapterTitle, !chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return chapterTitle
        }
        if let title = segment.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        return "Segment \(segment.segmentIndex + 1)"
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(displayName)
                        .font(.body.weight(isCurrentSegment ? .bold : .regular))
                        .foregroundColor(isCurrentSegment ? appAccent : .primary)
                        .lineLimit(2)

                    Spacer()
                    
                    HStack(spacing: 4) {
                        // Sync status indicator
                        WatchSyncStatusChip(status: syncStatus, showText: false)
                            .scaleEffect(0.8)
                        
                        if isCurrentSegment {
                            Image(systemName: "speaker.wave.2")
                                .font(.caption)
                                .foregroundColor(appAccent)
                        }
                    }
                }

                Text("\(formatTime(displayStart)) – \(formatTime(displayStart + displayDuration))")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }

    private func formatTime(_ time: Double) -> String {
        let hours = Int(time) / 3600
        let minutes = Int(time) / 60 % 60
        let seconds = Int(time) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }
}

struct WatchChapterView_Previews: PreviewProvider {
    static var previews: some View {
        let viewModel = WatchViewModel()
        let audioManager = WatchAudioManager()
        var chapters: [WatchChapter] = []
        for i in 1...10 {
            chapters.append(WatchChapter(id: UUID(), title: "Chapter \(i)", startTime: Double(i * 300)))
        }
        let audiobook = WatchAudiobook(id: UUID(), title: "Test Book", author: "Test Author", coverImageData: nil, duration: 36000, chapters: chapters, bookmarks: [], segments: [], dateAdded: Date(), lastPlayedDate: Date(), hasSegments: false)
        viewModel.currentAudiobook = audiobook
        viewModel.currentChapterIndex = 2

        return Group {
            WatchChapterView(watchViewModel: viewModel, audioManager: audioManager)
                .previewDevice("Apple Watch Series 7 - 45mm")
                .previewDisplayName("45mm")
            
            WatchChapterView(watchViewModel: viewModel, audioManager: audioManager)
                .previewDevice("Apple Watch Series 7 - 41mm")
                .previewDisplayName("41mm")
            
            WatchChapterView(watchViewModel: viewModel, audioManager: audioManager)
                .previewDevice("Apple Watch SE - 40mm")
                .previewDisplayName("40mm")
        }
    }
}
