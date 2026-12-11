//
//  AudaraWatchApp_Watch_AppTests.swift
//  AudaraWatchApp Watch AppTests
//
//  Created by Rob Williams on 2025-08-27.
//

import Testing
import Foundation
@testable import AudaraWatchApp_Watch_App

struct AudaraWatchApp_Watch_AppTests {

    @Test @MainActor
    func testPlayLocalEpisode_ClearsAudiobookContextAndSetsEpisodeContext() throws {
        let viewModel = WatchViewModel()
        viewModel.currentAudiobook = WatchAudiobook(
            title: "Book",
            author: "Author",
            duration: 300,
            chapters: [WatchChapter(title: "Chapter 1", startTime: 0, duration: 300)]
        )
        viewModel.currentChapterIndex = 4

        let episode = WatchEpisode(
            id: UUID(),
            podcastId: UUID(),
            title: "Episode",
            podcastTitle: "Podcast",
            duration: 120
        )

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let fileURL = docs.appendingPathComponent("episode_\(episode.id.uuidString).m4a")
        try Data().write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        viewModel.playLocalEpisode(episode: episode)

        #expect(viewModel.currentEpisode?.id == episode.id)
        #expect(viewModel.currentAudiobook == nil)
        #expect(viewModel.currentChapterIndex == 0)
        #expect(viewModel.skipForwardInterval == 30.0)
        #expect(viewModel.skipBackwardInterval == 15.0)
    }

    @Test @MainActor
    func testLoadAudiobook_ClearsEpisodeContext() {
        let viewModel = WatchViewModel()
        viewModel.currentEpisode = WatchEpisode(
            id: UUID(),
            podcastId: UUID(),
            title: "Episode",
            podcastTitle: "Podcast",
            duration: 240
        )

        let audiobook = WatchAudiobook(
            id: UUID(),
            title: "Book",
            author: "Author",
            duration: 1800,
            chapters: [WatchChapter(title: "Chapter 1", startTime: 0, duration: 300)]
        )

        viewModel.loadAudiobook(audiobook)

        #expect(viewModel.currentEpisode == nil)
        #expect(viewModel.currentAudiobook?.id == audiobook.id)
        #expect(viewModel.skipForwardInterval == 15.0)
        #expect(viewModel.skipBackwardInterval == 15.0)
    }

    @Test @MainActor
    func testApplySyncedPreferences_PersistsValidAccent() {
        let suiteName = "AudaraWatchApp_Watch_AppTests.\(#function)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let viewModel = WatchViewModel()

        let didChange = viewModel.applySyncedPreferences(
            from: ["accentColor": AccentColorOption.teal.rawValue],
            defaults: defaults
        )

        #expect(didChange)
        #expect(defaults.string(forKey: AppPreferenceKey.accentColor) == AccentColorOption.teal.rawValue)

        defaults.removePersistentDomain(forName: suiteName)
    }

    @Test @MainActor
    func testApplySyncedPreferences_IgnoresUnknownAccentAndPreservesStoredValue() {
        let suiteName = "AudaraWatchApp_Watch_AppTests.\(#function)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(AccentColorOption.crimson.rawValue, forKey: AppPreferenceKey.accentColor)
        let viewModel = WatchViewModel()

        let didChange = viewModel.applySyncedPreferences(
            from: ["accentColor": "futureAccent"],
            defaults: defaults
        )

        #expect(!didChange)
        #expect(defaults.string(forKey: AppPreferenceKey.accentColor) == AccentColorOption.crimson.rawValue)

        defaults.removePersistentDomain(forName: suiteName)
    }

    @Test @MainActor
    func testApplySyncedPreferences_ReapplyingSameAccentDoesNotReportChange() {
        let suiteName = "AudaraWatchApp_Watch_AppTests.\(#function)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(AccentColorOption.amethyst.rawValue, forKey: AppPreferenceKey.accentColor)
        let viewModel = WatchViewModel()

        let didChange = viewModel.applySyncedPreferences(
            from: ["accentColor": AccentColorOption.amethyst.rawValue],
            defaults: defaults
        )

        #expect(!didChange)
        #expect(defaults.string(forKey: AppPreferenceKey.accentColor) == AccentColorOption.amethyst.rawValue)

        defaults.removePersistentDomain(forName: suiteName)
    }

}
