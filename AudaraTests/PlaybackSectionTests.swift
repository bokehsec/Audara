import XCTest
import CoreData
import MediaPlayer
@testable import Audara

final class PlaybackSectionTests: XCTestCase {
    func testChapterBoundsAndExactBoundarySelectNextChapter() {
        let sections = PlaybackSectionTimeline.build(duration: 3600, parts: [
            .init(start: 0, duration: 3600, markers: [.init(time: 0, title: "One"), .init(time: 1200, title: "Two")])
        ])
        XCTAssertEqual(sections.map(\.duration), [1200, 2400])
        XCTAssertEqual(PlaybackSectionTimeline.index(at: 1199.9, in: sections), 0)
        XCTAssertEqual(PlaybackSectionTimeline.index(at: 1200, in: sections), 1)
        XCTAssertEqual(sections[1].elapsed(at: 1500), 300)
        XCTAssertEqual(sections[1].absoluteTime(forProgress: 0.5), 2400)
        XCTAssertEqual(PlaybackSectionTimeline.index(at: 3600, in: sections), 1)
        XCTAssertEqual(sections[1].progress(at: 3600), 1)
    }

    func testChapterlessSixteenHourBookNeedsNoStoredSegments() {
        let sections = PlaybackSectionTimeline.build(duration: 16 * 3600, parts: [])
        XCTAssertEqual(sections.count, 32)
        XCTAssertTrue(sections.allSatisfy { $0.kind == .segment && $0.duration == 1800 })
        XCTAssertEqual(sections.last?.end, 16 * 3600)
        XCTAssertEqual(sections[8].absoluteTime(forElapsed: 300), 14700)
    }

    func testFallbackAlsoBoundsShortBooksAndLastPartialSegment() {
        let sections = PlaybackSectionTimeline.build(duration: 4000, parts: [])
        XCTAssertEqual(sections.map(\.duration), [1800, 1800, 400])
    }

    func testMultipartChaptersUseGlobalOffsetsAndMissingChaptersUseSegments() {
        let sections = PlaybackSectionTimeline.build(duration: 7000, parts: [
            .init(start: 0, duration: 2000, markers: [.init(time: 0, title: "A"), .init(time: 1000, title: "B")]),
            .init(start: 2000, duration: 2000, markers: [.init(time: 0, title: "C"), .init(time: 500, title: "D")]),
            .init(start: 4000, duration: 3000, markers: [])
        ])
        XCTAssertEqual(sections.map(\.start), [0, 1000, 2000, 2500, 4000, 5800])
        XCTAssertEqual(sections.map(\.end), [1000, 2000, 2500, 4000, 5800, 7000])
        XCTAssertEqual(sections[3].title, "D")
        XCTAssertEqual(sections[4].kind, .segment)
    }

    func testMalformedMarkersAreFilteredSortedAndDeduplicatedWithIntroPreserved() {
        let sections = PlaybackSectionTimeline.build(duration: 1000, parts: [
            .init(start: 0, duration: 1000, markers: [
                .init(time: 500, title: "Second"), .init(time: .nan, title: nil),
                .init(time: -20, title: nil), .init(time: 100, title: "First"),
                .init(time: 100, title: "Duplicate"), .init(time: 1000, title: "Outside"),
                .init(time: .infinity, title: nil)
            ])
        ])
        XCTAssertEqual(sections.map(\.start), [0, 100, 500])
        XCTAssertEqual(sections.map(\.end), [100, 500, 1000])
        XCTAssertEqual(sections.first?.kind, .segment)
        XCTAssertTrue(sections.allSatisfy { $0.duration > 0 })
    }

    func testInvalidDurationAndClampedConversions() {
        for duration in [0.0, -1, .nan, .infinity] {
            XCTAssertTrue(PlaybackSectionTimeline.build(duration: duration, parts: []).isEmpty)
        }
        let section = PlaybackSection(start: 1800, end: 3600, title: "Segment 2", kind: .segment)
        XCTAssertEqual(section.absoluteTime(forElapsed: -20), 1800)
        XCTAssertEqual(section.absoluteTime(forElapsed: 5000), 3600)
        XCTAssertEqual(section.absoluteTime(forProgress: .nan), 1800)
        XCTAssertEqual(section.elapsed(at: .nan), 0)
    }

    func testCapturedScrubRangeDoesNotMoveWhenPlaybackCrossesBoundary() {
        let sections = PlaybackSectionTimeline.build(duration: 3600, parts: [])
        let captured = sections[PlaybackSectionTimeline.index(at: 1799, in: sections)!]
        let live = sections[PlaybackSectionTimeline.index(at: 1801, in: sections)!]
        XCTAssertEqual(captured.absoluteTime(forProgress: 0.5), 900)
        XCTAssertEqual(live.absoluteTime(forProgress: 0.5), 2700)
    }
}

@MainActor
final class PlaybackSectionIntegrationTests: XCTestCase {
    private var persistence: PersistenceController!

    override func setUp() {
        super.setUp()
        persistence = PersistenceController(inMemory: true)
        AudioManager.shared.resetForTesting()
    }

    override func tearDown() {
        AudioManager.shared.resetForTesting()
        persistence = nil
        super.tearDown()
    }

    private func book(position: Double, duration: Double = 16 * 3600) -> Audiobook {
        let book = Audiobook(context: persistence.viewContext)
        book.id = UUID()
        book.title = "Long Book"
        book.duration = duration
        book.currentTime = position
        return book
    }

    func testEnginePublishesLocalSystemTimelineWithoutPlayerViewModel() throws {
        let book = book(position: 7500)
        AudioManager.shared.setupAudiobookPlayerForTesting(audiobook: book, duration: book.duration)
        let info = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? Double, 1800)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 300)
        XCTAssertEqual(AudioManager.shared.currentTime, 7500)
        XCTAssertEqual(book.currentTime, 7500)
        let target = try XCTUnwrap(MediaPlayerManager.shared.systemSeekTarget(for: 600))
        XCTAssertEqual(target.time, 7800)
        XCTAssertEqual(target.playableID, book.playableId)
    }

    func testBoundaryRefreshAndPendingRemoteTargetRetainCorrectOffsets() throws {
        let book = book(position: 1799)
        AudioManager.shared.setupAudiobookPlayerForTesting(audiobook: book, duration: book.duration)
        let captured = try XCTUnwrap(MediaPlayerManager.shared.systemSeekTarget(for: 300))
        AudioManager.shared.currentTime = 1801
        MediaPlayerManager.shared.refreshAudiobookNowPlaying()
        let info = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 1)
        XCTAssertEqual(captured.time, 300)
        XCTAssertEqual(MediaPlayerManager.shared.systemSeekTarget(for: 300)?.time, 2100)
    }

    func testViewModelReceivesSameSectionsAndKeepsOverallProgress() {
        let book = book(position: 2700, duration: 7200)
        let viewModel = PlayerViewModel(viewContext: persistence.viewContext)
        AudioManager.shared.setupAudiobookPlayerForTesting(audiobook: book, duration: book.duration)
        XCTAssertEqual(viewModel.sectionProgress, 0.5)
        XCTAssertEqual(viewModel.progress, 0.375)
        XCTAssertEqual(viewModel.chapters.count, 4)
        XCTAssertEqual(viewModel.sectionLabel, "Segment 2 of 4")
    }

    func testPodcastSwitchRestoresWholeItemTimelineAndClearsSections() throws {
        let book = book(position: 7500)
        AudioManager.shared.setupAudiobookPlayerForTesting(audiobook: book, duration: book.duration)
        let episode = PreviewPlayableEpisode(title: "Episode", podcastTitle: "Show", podcastAuthor: nil,
                                             subtitle: nil, artworkData: nil, duration: 4000,
                                             streamURL: URL(string: "https://example.com/test.mp3"))
        let result = AudioManager.shared.preparePlayablePlaybackForTesting(from: try XCTUnwrap(episode.streamURL), playable: episode)
        guard case .success = result else { return XCTFail("Podcast setup failed") }
        XCTAssertTrue(AudioManager.shared.playbackSections.isEmpty)
        XCTAssertEqual(MediaPlayerManager.shared.systemSeekTarget(for: 600)?.time, 600)
        XCTAssertEqual(MediaPlayerManager.shared.systemSeekTarget(for: 600)?.playableID, episode.playableId)
        let info = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(info[MPMediaItemPropertyPlaybackDuration] as? Double, 4000)
        XCTAssertNil(info[MPNowPlayingInfoPropertyChapterNumber])
    }

    func testZeroDurationHasNoSeekRangeAndResetClearsSystemTarget() {
        let book = book(position: 0, duration: 0)
        AudioManager.shared.setupAudiobookPlayerForTesting(audiobook: book, duration: 0)
        XCTAssertTrue(AudioManager.shared.playbackSections.isEmpty)
        XCTAssertNil(MediaPlayerManager.shared.systemSeekTarget(for: 30))
        AudioManager.shared.resetForTesting()
        XCTAssertNil(MediaPlayerManager.shared.systemSeekTarget(for: 30))
    }
}
