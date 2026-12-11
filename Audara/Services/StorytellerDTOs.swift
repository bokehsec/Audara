//
//  StorytellerDTOs.swift
//  Audara
//
//  Wire types for the Storyteller v2 API, shaped from live responses of a
//  3.0.0-beta.40 server (docs/validation/2026-09-24-storyteller-api-contract.md).
//  Only fields Audara uses are decoded; unknown fields are ignored.
//

import Foundation

struct StorytellerTokenResponse: Decodable {
    let accessToken: String
    let tokenType: String?
    /// Unreliable on current servers (reported as expiryMs × 1000 − nowMs). Treat 401 as
    /// the renewal signal instead of scheduling renewal from this value.
    let expiresIn: Double?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
    }
}

struct StorytellerUser: Decodable, Equatable {
    let id: String
    let username: String?
    let permissions: [String: Bool]

    func has(_ permission: String) -> Bool { permissions[permission] == true }

    /// Permissions Audara needs: list/browse, download + status changes, positions.
    static let requiredPermissions = ["bookList", "bookRead", "bookDownload"]

    var missingPermissions: [String] {
        Self.requiredPermissions.filter { !has($0) }
    }
}

struct StorytellerServerDetails: Decodable {
    let id: String?
    let name: String?
    let version: String?
    let capabilities: [String]?
}

struct StorytellerStatus: Decodable, Equatable {
    let uuid: String
    let name: String
    let label: String?
    let isDefault: Bool?

    /// Stable names from the server's `statusKinds`; display labels may be localized.
    static let readingName = "Reading"
    static let readName = "Read"
    static let toReadName = "To read"
}

/// A Readium locator as stored by Storyteller. Audio positions carry a `t=` fragment;
/// readaloud (text) positions carry a sentence element ID in `fragments`.
struct StorytellerLocator: Codable, Equatable {
    var href: String
    var type: String
    var title: String?
    var locations: Locations?

    struct Locations: Codable, Equatable {
        var fragments: [String]?
        var progression: Double?
        var totalProgression: Double?
        var position: Int?
    }

    var timeFragmentSeconds: Double? {
        guard let fragment = locations?.fragments?.first(where: { $0.hasPrefix("t=") }) else { return nil }
        return Double(fragment.dropFirst(2))
    }
}

struct StorytellerPosition: Codable, Equatable {
    let locator: StorytellerLocator
    /// Unix milliseconds.
    let timestamp: Int64
}

struct StorytellerBookStatusRef: Decodable, Equatable {
    let uuid: String
    let name: String
}

struct StorytellerAudioAsset: Decodable, Equatable {
    let uuid: String?
    let missing: Bool?
    /// `d:<fileCount>:<bytes>:<hash>` for a directory of audio files.
    let fingerprint: String?
    let duration: Double?
    let fileSize: Int64?

    /// Number of audio files, parsed from the fingerprint; nil when unknown.
    var fileCount: Int? {
        guard let fingerprint else { return nil }
        let parts = fingerprint.split(separator: ":")
        guard parts.count >= 2, parts[0] == "d" else { return nil }
        return Int(parts[1])
    }
}

struct StorytellerReadaloudAsset: Decodable, Equatable {
    let uuid: String?
    let missing: Bool?
    /// `ALIGNED` when sentence timing is usable; e.g. `ERROR` when processing failed.
    let status: String?
    let fingerprint: String?
    let duration: Double?
    let fileSize: Int64?
}

struct StorytellerEbookAsset: Decodable, Equatable {
    let uuid: String?
    let missing: Bool?
}

struct StorytellerBook: Decodable, Equatable, Identifiable {
    let uuid: String
    let title: String
    let status: StorytellerBookStatusRef?
    let position: StorytellerPosition?
    let audiobook: StorytellerAudioAsset?
    let readaloud: StorytellerReadaloudAsset?
    let ebook: StorytellerEbookAsset?
    var authors: [StorytellerCreator] = []
    var narrators: [StorytellerCreator] = []

    var id: String { uuid }

    enum CodingKeys: String, CodingKey {
        case uuid, title, status, position, audiobook, readaloud, ebook, authors, narrators
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uuid = try c.decode(String.self, forKey: .uuid)
        title = try c.decode(String.self, forKey: .title)
        status = try c.decodeIfPresent(StorytellerBookStatusRef.self, forKey: .status)
        position = try c.decodeIfPresent(StorytellerPosition.self, forKey: .position)
        audiobook = try c.decodeIfPresent(StorytellerAudioAsset.self, forKey: .audiobook)
        readaloud = try c.decodeIfPresent(StorytellerReadaloudAsset.self, forKey: .readaloud)
        ebook = try c.decodeIfPresent(StorytellerEbookAsset.self, forKey: .ebook)
        // Creator shapes vary by server version; never fail a whole catalog page over them.
        authors = (try? c.decodeIfPresent([StorytellerCreator].self, forKey: .authors)) ?? []
        narrators = (try? c.decodeIfPresent([StorytellerCreator].self, forKey: .narrators)) ?? []
    }

    /// Title for display: server titles sometimes carry stray leading separators (" - 06/16").
    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—_:·|")))
        return trimmed.isEmpty ? "Untitled" : trimmed
    }

    /// Up to two cleaned author names, e.g. "Joseph Heller" rather than "Heller, Joseph, Joseph Heller".
    var authorLine: String? {
        let names = Self.cleanedAuthors(authors.map(\.name), title: title)
        guard !names.isEmpty else { return nil }
        return names.count > 2 ? names.prefix(2).joined(separator: ", ") + " et al." : names.joined(separator: ", ")
    }

    /// Normalizes "Last, First" to "First Last", drops duplicates (ignoring case, spacing and
    /// punctuation), and drops title fragments that bad metadata files as authors
    /// (e.g. "SurelyYou'reJoking" and "Mr.Feynman!" for "Surely You're Joking, Mr. Feynman!").
    static func cleanedAuthors(_ raw: [String], title: String) -> [String] {
        let titleWords = title.split(whereSeparator: { $0.isWhitespace }).map { comparable(String($0)) }.filter { !$0.isEmpty }
        var seen = Set<String>()
        var result: [String] = []
        for name in raw {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if isTitleFragment(trimmed, titleWords: titleWords) { continue }
            let display = naturalOrder(trimmed)
            let key = comparable(display)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(display)
        }
        return result
    }

    private static func naturalOrder(_ name: String) -> String {
        let parts = name.split(separator: ",", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              !["jr", "jr.", "sr", "sr.", "ii", "iii", "phd", "md"].contains(parts[1].lowercased()) else { return name }
        return "\(parts[1]) \(parts[0])"
    }

    private static func comparable(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// A space-free "name" that spells two or more consecutive title words.
    private static func isTitleFragment(_ name: String, titleWords: [String]) -> Bool {
        guard !name.contains(where: { $0.isWhitespace }), titleWords.count >= 2 else { return false }
        let key = comparable(name)
        guard key.count >= 4 else { return false }
        for start in titleWords.indices {
            var joined = titleWords[start]
            for end in titleWords.indices where end > start {
                joined += titleWords[end]
                if joined == key { return true }
                if joined.count > key.count { break }
            }
        }
        return false
    }
}

struct StorytellerCreator: Decodable, Equatable {
    let name: String
}

/// Whether a catalog entry can be imported, and how it will sync.
enum StorytellerEligibility: Equatable {
    /// Audio-only (or unaligned) book: audio positions sync.
    case audiobook
    /// Aligned readaloud: positions sync as text locators via the sentence clip index.
    case readaloud
    case ineligible(StorytellerIneligibilityReason)

    var isImportable: Bool {
        if case .ineligible = self { return false }
        return true
    }
}

enum StorytellerIneligibilityReason: String, Equatable {
    case ebookOnly
    case audioMissing
    case audioUnprocessed
}

extension StorytellerBook {
    var listeningProgress: Double? {
        guard let progress = position?.locator.locations?.totalProgression,
              progress.isFinite, progress >= 0, progress <= 1 else { return nil }
        return progress
    }

    var hasUnfinishedPosition: Bool {
        guard let progress = listeningProgress else { return false }
        return progress > 0.01 && progress < 1
    }

    var eligibility: StorytellerEligibility {
        guard let audiobook else { return .ineligible(.ebookOnly) }
        if audiobook.missing == true { return .ineligible(.audioMissing) }
        guard let duration = audiobook.duration, duration > 0, audiobook.fingerprint != nil else {
            return .ineligible(.audioUnprocessed)
        }
        if let readaloud, readaloud.missing != true, readaloud.status == "ALIGNED" {
            return .readaloud
        }
        return .audiobook
    }
}

/// `GET /api/v2/books/{id}/listen/manifest.json`. For single files with chapters the
/// reading order lists server-generated per-chapter tracks, not the downloaded file.
struct StorytellerListenManifest: Decodable, Equatable {
    let readingOrder: [Link]
    let toc: [Link]?

    struct Link: Decodable, Equatable {
        let href: String
        let type: String?
        let title: String?
        let duration: Double?
        let size: Int64?
    }

    var totalDuration: Double { readingOrder.reduce(0) { $0 + ($1.duration ?? 0) } }
}

/// Download representations accepted by `GET /api/v2/books/{id}/files?format=`.
enum StorytellerDownloadFormat: String {
    /// Single file as-is, or a ZIP of the audio files.
    case audiobook
    /// ZIP of audio files plus a Readium audiobook manifest.
    case audiobookPackage = "audiobook-rpf"
    /// EPUB with media overlays; used via byte ranges for its SMIL timing only.
    case readaloud
}
