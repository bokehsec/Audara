import XCTest
import Combine
import CoreData
import MediaPlayer
@testable import Audara

@MainActor
final class AudioManagerVolumeModeTests: XCTestCase {

    private let volumeKey = "phone_player_volume"
    private var originalVolume: Any?
    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!
    private var temporaryDirectories: [URL] = []
    private var cancellables = Set<AnyCancellable>()

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
        originalVolume = UserDefaults.standard.object(forKey: volumeKey)
        AudioManager.shared.resetForTesting()
    }

    override func tearDown() {
        restoreDefaults()
        temporaryDirectories.forEach { try? FileManager.default.removeItem(at: $0) }
        temporaryDirectories = []
        cancellables.removeAll()
        context = nil
        persistenceController = nil
        AudioManager.shared.resetForTesting()
        super.tearDown()
    }

    func testPreparePlayablePlayback_PlayerVolumeAlwaysOne() throws {
        let playable = PreviewPlayableEpisode(
            title: "Test Episode",
            podcastTitle: "Test Podcast",
            podcastAuthor: nil,
            subtitle: nil,
            artworkData: nil,
            duration: 1800,
            streamURL: URL(string: "https://example.com/test.mp3")
        )

        let url = try XCTUnwrap(playable.streamURL)
        let result = AudioManager.shared.preparePlayablePlaybackForTesting(from: url, playable: playable)

        guard case .success = result else {
            return XCTFail("Expected preparePlayablePlayback to succeed")
        }
        XCTAssertEqual(Double(AudioManager.shared.playerVolumeForTesting ?? -1), 1.0, accuracy: 0.001,
                       "player.volume should always be 1.0 after setup (system volume controls output)")
    }

    func testSetVolume_UpdatesPublishedVolume() {
        AudioManager.shared.setVolume(0.5)
        XCTAssertEqual(AudioManager.shared.volume, 0.5, accuracy: 0.001)

        let stored = UserDefaults.standard.double(forKey: volumeKey)
        XCTAssertEqual(stored, 0.5, accuracy: 0.001)
    }

    func testSetVolume_ClampsToRange() {
        AudioManager.shared.setVolume(-0.1)
        XCTAssertEqual(AudioManager.shared.volume, 0.0, accuracy: 0.001)

        AudioManager.shared.setVolume(1.5)
        XCTAssertEqual(AudioManager.shared.volume, 1.0, accuracy: 0.001)
    }

    func testPreparePlayablePlayback_PublishesNewEpisodeTimelineImmediately() throws {
        AudioManager.shared.currentTime = 420
        AudioManager.shared.duration = 3600

        var playable = PreviewPlayableEpisode(
            title: "New Episode",
            podcastTitle: "New Podcast",
            podcastAuthor: "New Host",
            subtitle: nil,
            artworkData: nil,
            duration: 1800,
            streamURL: URL(string: "https://example.com/new.mp3")
        )
        playable.currentTime = 75

        let url = try XCTUnwrap(playable.streamURL)
        let result = AudioManager.shared.preparePlayablePlaybackForTesting(from: url, playable: playable)

        guard case .success = result else {
            return XCTFail("Expected preparePlayablePlayback to succeed")
        }

        XCTAssertEqual(AudioManager.shared.currentTime, 75, accuracy: 0.001)
        XCTAssertEqual(AudioManager.shared.duration, 1800, accuracy: 0.001)

        let nowPlayingInfo = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(nowPlayingInfo[MPMediaItemPropertyTitle] as? String, "New Episode")
        let elapsed = try XCTUnwrap(nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval)
        let duration = try XCTUnwrap(nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] as? TimeInterval)
        XCTAssertEqual(elapsed, 75, accuracy: 0.001)
        XCTAssertEqual(duration, 1800, accuracy: 0.001)
    }

    func testAudiobookSetupPublishesZeroTimelineBeforeCurrentPlayable() throws {
        AudioManager.shared.currentTime = 20_750
        AudioManager.shared.duration = 51_600

        let audiobook = makeSimpleAudiobook(title: "Never Played", duration: 51_600)
        audiobook.currentTime = 0

        var observedTimeWhenAudiobookPublished: TimeInterval?
        AudioManager.shared.$currentPlayable
            .sink { playable in
                guard playable?.playableId == audiobook.playableId else { return }
                observedTimeWhenAudiobookPublished = AudioManager.shared.currentTime
            }
            .store(in: &cancellables)

        AudioManager.shared.setupAudiobookPlayerForTesting(
            audiobook: audiobook,
            duration: audiobook.duration
        )

        let publishedTime = try XCTUnwrap(observedTimeWhenAudiobookPublished)
        XCTAssertEqual(publishedTime, 0, accuracy: 0.001)
        XCTAssertEqual(AudioManager.shared.currentTime, 0, accuracy: 0.001)
        XCTAssertEqual(AudioManager.shared.duration, 51_600, accuracy: 0.001)
        XCTAssertEqual(AudioManager.shared.currentPlayable?.playableId, audiobook.playableId)
    }

    func testAudiobookSetupExplicitRestartPublishesZeroWithoutMutatingSavedCompletion() {
        let audiobook = makeSimpleAudiobook(title: "Completed", duration: 3600)
        audiobook.currentTime = 3600
        audiobook.isCompleted = true

        AudioManager.shared.setupAudiobookPlayerForTesting(
            audiobook: audiobook, duration: audiobook.duration, startFromBeginning: true
        )

        XCTAssertEqual(AudioManager.shared.currentTime, 0, accuracy: 0.001)
        XCTAssertEqual(audiobook.currentTime, 3600, "Loading must not speculate about persisted progress")
        XCTAssertTrue(audiobook.isCompleted)
    }

    func testAudiobookSetupDefaultPreservesMidBookResumePosition() {
        let audiobook = makeSimpleAudiobook(title: "In Progress", duration: 3600)
        audiobook.currentTime = 125

        AudioManager.shared.setupAudiobookPlayerForTesting(audiobook: audiobook, duration: audiobook.duration)

        XCTAssertEqual(AudioManager.shared.currentTime, 125, accuracy: 0.001)
        XCTAssertEqual(audiobook.currentTime, 125, accuracy: 0.001)
    }

    func testMultipartPlaybackContext_LoadsSavedPositionInLaterPart() throws {
        let audiobook = try makeMultipartAudiobook(durations: [100, 200, 300])

        let context = try XCTUnwrap(
            AudioManager.shared.sourcePartPlaybackContextForTesting(audiobook: audiobook, targetTime: 125)
        )

        XCTAssertEqual(context.partIndex, 1)
        XCTAssertEqual(context.partStartTime, 100, accuracy: 0.001)
        XCTAssertEqual(context.localOffset, 25, accuracy: 0.001)
    }

    func testMultipartPlaybackContext_MapsSeekAcrossPartBoundary() throws {
        let audiobook = try makeMultipartAudiobook(durations: [100, 200, 300])

        let boundaryContext = try XCTUnwrap(
            AudioManager.shared.sourcePartPlaybackContextForTesting(audiobook: audiobook, targetTime: 100)
        )
        let laterContext = try XCTUnwrap(
            AudioManager.shared.sourcePartPlaybackContextForTesting(audiobook: audiobook, targetTime: 301)
        )

        XCTAssertEqual(boundaryContext.partIndex, 1)
        XCTAssertEqual(boundaryContext.localOffset, 0, accuracy: 0.001)
        XCTAssertEqual(laterContext.partIndex, 2)
        XCTAssertEqual(laterContext.localOffset, 1, accuracy: 0.001)
    }

    func testMultipartPlaybackContext_IdentifiesNextPartForAutoAdvance() throws {
        let audiobook = try makeMultipartAudiobook(durations: [100, 200, 300])

        XCTAssertEqual(AudioManager.shared.nextSourcePartStartTimeForTesting(audiobook: audiobook, afterPartIndex: 0), 100)
        XCTAssertEqual(AudioManager.shared.nextSourcePartStartTimeForTesting(audiobook: audiobook, afterPartIndex: 1), 300)
        XCTAssertNil(AudioManager.shared.nextSourcePartStartTimeForTesting(audiobook: audiobook, afterPartIndex: 2))
    }

    private func restoreDefaults() {
        if let originalVolume {
            UserDefaults.standard.set(originalVolume, forKey: volumeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: volumeKey)
        }
    }

    private func makeSimpleAudiobook(title: String, duration: Double) -> Audiobook {
        let audiobook = Audiobook(context: context)
        audiobook.id = UUID()
        audiobook.title = title
        audiobook.duration = duration
        audiobook.currentTime = 0
        audiobook.dateAdded = Date()
        audiobook.isCompleted = false
        audiobook.fileURL = URL(string: "https://example.com/\(UUID().uuidString).mp3")
        return audiobook
    }

    private func makeMultipartAudiobook(durations: [Double]) throws -> Audiobook {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioManagerMultipartTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)

        let audiobook = Audiobook(context: context)
        audiobook.id = UUID()
        audiobook.title = "Multipart Test"
        audiobook.duration = durations.reduce(0, +)
        audiobook.currentTime = 0
        audiobook.dateAdded = Date()
        audiobook.isCompleted = false

        var startTime = 0.0
        for (index, duration) in durations.enumerated() {
            let fileURL = directory.appendingPathComponent("part-\(index + 1).mp3")
            try Data("part-\(index + 1)".utf8).write(to: fileURL)

            if index == 0 {
                audiobook.fileURL = fileURL
            }

            let sourcePart = AudiobookSourcePart(context: context)
            sourcePart.id = UUID()
            sourcePart.partIndex = Int32(index)
            sourcePart.title = "Part \(index + 1)"
            sourcePart.fileURL = fileURL
            sourcePart.fileRelativePath = nil
            sourcePart.startTime = startTime
            sourcePart.duration = duration
            sourcePart.fileSize = Int64((try? Data(contentsOf: fileURL).count) ?? 0)
            sourcePart.audiobook = audiobook
            startTime += duration
        }

        try context.save()
        return audiobook
    }
}
