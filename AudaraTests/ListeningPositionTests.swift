import XCTest
import AVFoundation
import CoreData
@testable import Audara

/// Listening-position rules across Library actions, replays and Watch hand-offs.
@MainActor
final class ListeningPositionTests: XCTestCase {

    private var persistenceController: PersistenceController!
    private var context: NSManagedObjectContext!
    private var temporaryDirectories: [URL] = []

    override func setUp() {
        super.setUp()
        persistenceController = PersistenceController(inMemory: true)
        context = persistenceController.viewContext
        AudioManager.shared.resetForTesting()
    }

    override func tearDown() {
        AudioManager.shared.isPlaying = false
        AudioManager.shared.resetForTesting()
        temporaryDirectories.forEach { try? FileManager.default.removeItem(at: $0) }
        temporaryDirectories = []
        context = nil
        persistenceController = nil
        super.tearDown()
    }

    // MARK: - P2: an accepted Watch position moves a loaded, paused phone player

    func testAcceptedWatchPosition_MovesPausedPhonePlayer() async throws {
        let audiobook = try makePlayableAudiobook(seconds: 120)
        AudioManager.shared.setupAudiobookPlayerForTesting(audiobook: audiobook, duration: 120)
        try await waitForPlayerReady()
        XCTAssertFalse(AudioManager.shared.isPlaying)

        WatchConnectivityManager.applyAcceptedPosition(60, to: AudioManager.shared)

        let moved = await waitUntil { abs((AudioManager.shared.playerPositionForTesting ?? 0) - 60) < 0.5 }
        XCTAssertTrue(moved, "Play on the phone must resume where the Watch left off, not at the player's old spot (player at \(AudioManager.shared.playerPositionForTesting ?? -1)s)")
        XCTAssertEqual(AudioManager.shared.currentTime, 60, accuracy: 0.5)
    }

    func testAcceptedWatchPosition_NeverMovesPlayingPhonePlayer() async throws {
        let audiobook = try makePlayableAudiobook(seconds: 120)
        AudioManager.shared.setupAudiobookPlayerForTesting(audiobook: audiobook, duration: 120)
        try await waitForPlayerReady()
        AudioManager.shared.isPlaying = true

        WatchConnectivityManager.applyAcceptedPosition(60, to: AudioManager.shared)

        _ = await waitUntil(timeout: 0.5) { false }
        XCTAssertEqual(AudioManager.shared.playerPositionForTesting ?? -1, 0, accuracy: 0.5)
    }

    // MARK: - P3: Mark Unfinished and replaying finished items

    func testLibraryMarkFinishedThenUnfinished_StartsFromBeginning() {
        let audiobook = makeAudiobook(duration: 3600)
        audiobook.currentTime = 1200

        audiobook.setFinishedFromLibrary(true)
        XCTAssertTrue(audiobook.isCompleted)
        XCTAssertEqual(audiobook.currentTime, 3600, accuracy: 0.001)

        audiobook.setFinishedFromLibrary(false)
        XCTAssertFalse(audiobook.isCompleted)
        XCTAssertEqual(audiobook.currentTime, 0, accuracy: 0.001, "Unfinished books start from the beginning")
        XCTAssertFalse(audiobook.shouldRestartCompletedPlayback)
    }

    func testReplayingFinishedBook_SavedProgressMakesItInProgress() throws {
        let audiobook = makeAudiobook(duration: 3600)
        audiobook.isCompleted = true
        audiobook.currentTime = 3600
        audiobook.lastPlayedDate = Date()
        try context.save()

        PlaybackReplayPolicy.applyPlaybackPosition(42, to: audiobook, whilePlaying: true)
        try context.save()

        XCTAssertFalse(audiobook.isCompleted)
        XCTAssertEqual(audiobook.currentTime, 42, accuracy: 0.001)
        let continueIDs = try HomeFeedPolicy.continueListeningObjectIDs(in: context)
        XCTAssertTrue(continueIDs.contains(audiobook.objectID), "A replayed book returns to Continue Listening")
    }

    func testFinishedBook_PositionSavedWhilePausedOrAtTheEnd_StaysFinished() {
        let audiobook = makeAudiobook(duration: 3600)
        audiobook.isCompleted = true
        audiobook.currentTime = 3600

        PlaybackReplayPolicy.applyPlaybackPosition(42, to: audiobook, whilePlaying: false)
        XCTAssertTrue(audiobook.isCompleted, "Scrubbing a finished book without playing it does not unfinish it")

        PlaybackReplayPolicy.applyPlaybackPosition(3600, to: audiobook, whilePlaying: true)
        XCTAssertTrue(audiobook.isCompleted)
    }

    func testReplayingPlayedEpisode_SavedProgressMakesItInProgress() {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.title = "Episode"
        episode.duration = 1800
        episode.isPlayed = true
        episode.currentTime = 0

        PlaybackReplayPolicy.applyPlaybackPosition(90, to: episode, whilePlaying: true)

        XCTAssertFalse(episode.isPlayed)
        XCTAssertEqual(episode.currentTime, 90, accuracy: 0.001)

        let unplayed = Episode(context: context)
        unplayed.duration = 1800
        unplayed.isPlayed = true
        PlaybackReplayPolicy.applyPlaybackPosition(1790, to: unplayed, whilePlaying: true)
        XCTAssertTrue(unplayed.isPlayed, "A position past the played threshold keeps the episode played")
    }

    // MARK: - Helpers

    private func makeAudiobook(duration: Double) -> Audiobook {
        let audiobook = Audiobook(context: context)
        audiobook.id = UUID()
        audiobook.title = "Book"
        audiobook.duration = duration
        audiobook.currentTime = 0
        audiobook.dateAdded = Date()
        audiobook.isCompleted = false
        audiobook.fileURL = URL(string: "https://example.com/\(UUID().uuidString).mp3")
        return audiobook
    }

    /// A book backed by a real (silent) audio file so AVPlayer can load and seek it.
    private func makePlayableAudiobook(seconds: Double) throws -> Audiobook {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ListeningPositionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        let url = directory.appendingPathComponent("silence.caf")

        let sampleRate = 8_000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try file.write(from: buffer)

        let audiobook = makeAudiobook(duration: seconds)
        audiobook.fileURL = url
        return audiobook
    }

    private func waitForPlayerReady() async throws {
        let ready = await waitUntil(timeout: 5) { AudioManager.shared.playerItemIsReadyForTesting }
        XCTAssertTrue(ready, "Test audio never became ready to play")
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}
