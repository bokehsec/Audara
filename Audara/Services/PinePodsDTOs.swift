//
//  PinePodsDTOs.swift
//  Audara
//
//  Response shapes of the PinePods 0.9.2 API (verified against a live server). The server mixes key styles: `podcast_episodes`
//  uses mixed-case keys (`Episodetitle`), `user_history` and `get_episode_metadata` use
//  lowercase ones. Everything is decoded leniently into one `PinePodsEpisodeRecord`.
//

import Foundation

// MARK: - Dates

enum PinePodsDate {
    /// PinePods dates are UTC with no zone: `2026-12-08T22:25:51`, sometimes with a
    /// fractional second. A trailing `Z` or `+00:00` is tolerated.
    static func parse(_ raw: String?) -> Date? {
        guard var text = raw?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if text.hasSuffix("Z") { text.removeLast() }
        if text.hasSuffix("+00:00") { text.removeLast(6) }
        var fraction = 0.0
        if let dot = text.firstIndex(of: ".") {
            let digits = text[text.index(after: dot)...]
            if let value = Double("0." + digits) { fraction = value }
            text = String(text[..<dot])
        }
        guard let base = formatter.date(from: text) else { return nil }
        return base.addingTimeInterval(fraction)
    }

    static func format(_ date: Date) -> String { formatter.string(from: date) }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }()
}

// MARK: - Shows

struct PinePodsPodcast: Decodable, Equatable, Sendable {
    let podcastID: Int64
    let name: String
    let feedURL: String?
    let author: String?
    let episodeCount: Int?

    private enum CodingKeys: String, CodingKey {
        case podcastID = "podcastid", name = "podcastname", feedURL = "feedurl", author, episodeCount = "episodecount"
    }
}

struct PinePodsPodcastsResponse: Decodable, Sendable {
    let pods: [PinePodsPodcast]
}

// MARK: - Episodes

/// One episode as reported by the server, whichever endpoint it came from.
struct PinePodsEpisodeRecord: Equatable, Sendable {
    var episodeID: Int64
    var title: String?
    var pubDate: Date?
    var audioURL: String?
    var duration: Double?
    /// Seconds listened; nil when the server has no value.
    var listenDuration: Double?
    var completed: Bool
    var podcastName: String?
    /// When the listen was recorded (`user_history` only).
    var listenDate: Date?
    /// Server show ID (`get_episode_metadata` only).
    var podcastID: Int64?
    var feedURL: String?
    /// The server holds its own downloaded copy of the audio (`is_downloaded` / `downloaded`).
    var isDownloaded: Bool?
}

private struct FlexibleKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Reads fields by any of several key spellings, so one decoder serves mixed-case and
/// lowercase responses.
private struct FlexibleContainer {
    let container: KeyedDecodingContainer<FlexibleKey>

    func string(_ keys: String...) -> String? {
        for key in keys {
            if let value = try? container.decodeIfPresent(String.self, forKey: FlexibleKey(stringValue: key)) { return value }
        }
        return nil
    }

    func double(_ keys: String...) -> Double? {
        for key in keys {
            if let value = try? container.decodeIfPresent(Double.self, forKey: FlexibleKey(stringValue: key)) { return value }
        }
        return nil
    }

    func int64(_ keys: String...) -> Int64? {
        for key in keys {
            if let value = try? container.decodeIfPresent(Int64.self, forKey: FlexibleKey(stringValue: key)) { return value }
        }
        return nil
    }

    func bool(_ keys: String...) -> Bool? {
        for key in keys {
            if let value = try? container.decodeIfPresent(Bool.self, forKey: FlexibleKey(stringValue: key)) { return value }
        }
        return nil
    }
}

extension PinePodsEpisodeRecord: Decodable {
    init(from decoder: Decoder) throws {
        let fields = FlexibleContainer(container: try decoder.container(keyedBy: FlexibleKey.self))
        guard let id = fields.int64("Episodeid", "episodeid") else {
            throw DecodingError.keyNotFound(FlexibleKey(stringValue: "episodeid"),
                                            .init(codingPath: decoder.codingPath, debugDescription: "episode id missing"))
        }
        episodeID = id
        title = fields.string("Episodetitle", "episodetitle")
        pubDate = PinePodsDate.parse(fields.string("Episodepubdate", "episodepubdate"))
        audioURL = fields.string("Episodeurl", "episodeurl")
        duration = fields.double("Episodeduration", "episodeduration")
        listenDuration = fields.double("Listenduration", "listenduration")
        completed = fields.bool("Completed", "completed") ?? false
        podcastName = fields.string("podcastname", "Podcastname")
        listenDate = PinePodsDate.parse(fields.string("listendate", "Listendate"))
        podcastID = fields.int64("podcastid", "Podcastid")
        feedURL = fields.string("feedurl", "Feedurl")
        isDownloaded = fields.bool("is_downloaded", "downloaded", "Downloaded")
    }
}

struct PinePodsEpisodesPage: Decodable, Equatable, Sendable {
    let episodes: [PinePodsEpisodeRecord]
    let total: Int?

    private enum CodingKeys: String, CodingKey { case episodes, total }
}

struct PinePodsHistoryResponse: Decodable, Equatable, Sendable {
    let data: [PinePodsEpisodeRecord]
    let total: Int?
}

struct PinePodsEpisodeMetadataResponse: Decodable, Sendable {
    let episode: PinePodsEpisodeRecord
}

// MARK: - Account checks

struct PinePodsCheckResponse: Decodable, Sendable {
    let pinepodsInstance: Bool?
    private enum CodingKeys: String, CodingKey { case pinepodsInstance = "pinepods_instance" }
}

struct PinePodsUserResponse: Decodable, Sendable {
    let retrievedID: Int
    private enum CodingKeys: String, CodingKey { case retrievedID = "retrieved_id" }
}

// MARK: - Ad skipping (PP-2; decoded now so the contract is pinned by tests)

struct PinePodsAIStatus: Decodable, Equatable, Sendable {
    let available: Bool
    let transcriptionReady: Bool
    let adRemovalReady: Bool
    let downloadsEnabled: Bool

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = (try? c.decodeIfPresent(Bool.self, forKey: .available)) ?? false
        transcriptionReady = (try? c.decodeIfPresent(Bool.self, forKey: .transcriptionReady)) ?? false
        adRemovalReady = (try? c.decodeIfPresent(Bool.self, forKey: .adRemovalReady)) ?? false
        downloadsEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .downloadsEnabled)) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case available
        case transcriptionReady = "transcription_ready"
        case adRemovalReady = "ad_removal_ready"
        case downloadsEnabled = "downloads_enabled"
    }
}

struct PinePodsSkipSegment: Decodable, Equatable, Sendable {
    let segmentID: Int64
    let kind: String
    let startTime: Double
    let endTime: Double
    let source: String?
    let status: String?

    /// Only active or confirmed ads are skipped; silence marks and dismissed ads are not.
    var isSkippableAd: Bool {
        kind == "ad" && (status == "active" || status == "confirmed") && endTime > startTime
    }

    private enum CodingKeys: String, CodingKey {
        case segmentID = "segment_id", kind, startTime = "start_time", endTime = "end_time", source, status
    }
}

struct PinePodsAdAudio: Decodable, Equatable, Sendable {
    struct Analyzed: Decodable, Equatable, Sendable {
        let duration: Double
        let fingerprint: String?
        let source: String?
    }

    let analyzed: Analyzed?
    /// `match`, `mismatch`, `none` or `unknown`.
    let download: String?
}

struct PinePodsSkipSegments: Decodable, Equatable, Sendable {
    let segments: [PinePodsSkipSegment]
    let adAudio: PinePodsAdAudio?

    private enum CodingKeys: String, CodingKey { case segments, adAudio = "ad_audio" }
}
