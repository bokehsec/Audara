//
//  PreviewPlayableEpisode.swift
//  Audara
//
//  In-memory playable for preview episodes (streaming only)
//

import Foundation

struct PreviewPlayableEpisode: Playable, Identifiable {
    let id: UUID
    let title: String
    let podcastTitle: String
    let podcastAuthor: String?
    let subtitle: String?
    let artworkData: Data?
    let duration: TimeInterval
    let streamURL: URL?

    var currentTime: TimeInterval
    var isCompleted: Bool
    var lastPlayedDate: Date?

    init(
        id: UUID = UUID(),
        title: String,
        podcastTitle: String,
        podcastAuthor: String?,
        subtitle: String?,
        artworkData: Data?,
        duration: TimeInterval,
        streamURL: URL?
    ) {
        self.id = id
        self.title = title
        self.podcastTitle = podcastTitle
        self.podcastAuthor = podcastAuthor
        self.subtitle = subtitle
        self.artworkData = artworkData
        self.duration = duration
        self.streamURL = streamURL
        self.currentTime = 0
        self.isCompleted = false
        self.lastPlayedDate = nil
    }

    var playableId: UUID {
        id
    }

    var playableType: PlayableType {
        .podcastEpisode
    }

    var playableTitle: String {
        title
    }

    var playableAuthor: String? {
        podcastAuthor ?? podcastTitle
    }

    var playableSubtitle: String? {
        subtitle
    }

    var playableArtwork: Data? {
        artworkData
    }

    var playableDuration: TimeInterval {
        duration
    }

    var playableCurrentTime: TimeInterval {
        get { currentTime }
        set { currentTime = newValue }
    }

    var playableFileURL: URL? {
        nil
    }

    var playableStreamURL: URL? {
        streamURL
    }

    func savePlaybackState() throws {
        // Preview episodes are not persisted.
    }
}
