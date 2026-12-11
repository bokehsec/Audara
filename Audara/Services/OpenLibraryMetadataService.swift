import Foundation

struct OpenLibraryMetadata {
    let title: String?
    let author: String?
    let description: String?
}

final class OpenLibraryMetadataService {
    static let shared = OpenLibraryMetadataService()
    private let session: URLSession

    // Rate limiting to prevent API abuse
    private var lastRequestTime: Date?
    private let minimumRequestInterval: TimeInterval = 1.0  // 1 request per second

    private static var customSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15.0  // 15s max per request
        config.timeoutIntervalForResource = 30.0  // 30s total timeout
        config.waitsForConnectivity = true
        return URLSession(configuration: config)
    }()

    init(session: URLSession = customSession) {
        self.session = session
    }

    func fetchMetadata(title: String, author: String?, includeDescription: Bool) async throws -> OpenLibraryMetadata? {
        // Rate limiting: ensure minimum interval between requests
        if let lastRequest = lastRequestTime {
            let elapsed = Date().timeIntervalSince(lastRequest)
            if elapsed < minimumRequestInterval {
                let delay = minimumRequestInterval - elapsed
                #if DEBUG
                print("🌐 Rate limiting: waiting \(String(format: "%.1f", delay))s before next request")
                #endif
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        lastRequestTime = Date()

        let candidates = titleCandidates(from: title)
        guard !candidates.isEmpty else { return nil }

        for candidate in candidates {
            if let metadata = try await fetchMetadataOnce(title: candidate, author: author, includeDescription: includeDescription) {
                return metadata
            }
        }
        return nil
    }

    func isLikelyTrackPrefixedTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return stripTrackPrefix(from: trimmed) != trimmed
    }

    func isLikelyPlaceholderAuthor(_ author: String?) -> Bool {
        guard let trimmed = author?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return true
        }
        return trimmed.allSatisfy { $0.isNumber }
    }

    func isLowQualityDescription(_ description: String?) -> Bool {
        // Empty or nil descriptions are low quality
        guard let desc = description?.trimmingCharacters(in: .whitespacesAndNewlines),
              !desc.isEmpty else {
            return true
        }

        let lowercased = desc.lowercased()

        // Pattern 1: Known placeholder phrases
        let placeholders = [
            "no description",
            "description unavailable",
            "description not available",
            "not available",
            "n/a",
            "tbd",
            "coming soon",
            "description pending"
        ]
        for placeholder in placeholders {
            if lowercased.contains(placeholder) && desc.count < 50 {
                return true
            }
        }

        // Pattern 2: Very short descriptions (< 25 chars) - unlikely to be useful synopsis
        if desc.count < 25 {
            return true
        }

        // Pattern 3: Narrator-only descriptions
        // If starts with narrator prefix AND total length < 60 chars, it's probably JUST narrator metadata
        // 60 char threshold protects hybrid descriptions like "Read by X. [actual synopsis]"
        let narratorPrefixes = ["read by ", "narrated by ", "performed by ", "narrator:", "reader:"]
        for prefix in narratorPrefixes {
            if lowercased.hasPrefix(prefix) && desc.count < 60 {
                return true
            }
        }

        // Pattern 4: Numeric-only (ISBNs, catalog numbers)
        // Less than 3 letters total suggests it's not a real description
        let letterCount = desc.filter { $0.isLetter }.count
        if letterCount < 3 {
            return true
        }

        // If none of the low-quality patterns match, assume it's acceptable
        return false
    }

    private func fetchMetadataOnce(title: String, author: String?, includeDescription: Bool) async throws -> OpenLibraryMetadata? {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return nil }

        var components = URLComponents(string: "https://openlibrary.org/search.json")
        var queryItems = [
            URLQueryItem(name: "title", value: trimmedTitle),
            URLQueryItem(name: "limit", value: "5")
        ]
        if let author = author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            queryItems.append(URLQueryItem(name: "author", value: author))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { return nil }

        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return nil
        }

        let search = try JSONDecoder().decode(SearchResponse.self, from: data)
        var doc = selectBestDoc(from: search.docs, author: author)

        if doc == nil, let author = author, !author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            components?.queryItems = [
                URLQueryItem(name: "title", value: trimmedTitle),
                URLQueryItem(name: "limit", value: "5")
            ]
            if let fallbackUrl = components?.url {
                let (fallbackData, fallbackResponse) = try await session.data(from: fallbackUrl)
                if let fallbackHttp = fallbackResponse as? HTTPURLResponse, (200..<300).contains(fallbackHttp.statusCode) {
                    let fallbackSearch = try JSONDecoder().decode(SearchResponse.self, from: fallbackData)
                    doc = selectBestDoc(from: fallbackSearch.docs, author: nil)
                }
            }
        }

        guard let resolvedDoc = doc else { return nil }

        var description: String?
        if includeDescription, let key = resolvedDoc.key {
            description = try await fetchWorkDescription(for: key)
        }

        return OpenLibraryMetadata(title: resolvedDoc.title, author: resolvedDoc.authorName?.first, description: description)
    }

    private func selectBestDoc(from docs: [SearchDoc], author: String?) -> SearchDoc? {
        guard !docs.isEmpty else { return nil }
        guard let author = author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty else {
            return docs.first
        }

        let normalizedAuthor = author.lowercased()
        if let match = docs.first(where: { doc in
            doc.authorName?.contains(where: { $0.lowercased().contains(normalizedAuthor) }) == true
        }) {
            return match
        }

        return docs.first
    }

    private func fetchWorkDescription(for key: String) async throws -> String? {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return nil }

        let normalizedKey = trimmedKey.hasPrefix("/") ? trimmedKey : "/\(trimmedKey)"
        guard let url = URL(string: "https://openlibrary.org\(normalizedKey).json") else { return nil }

        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return nil
        }

        let work = try JSONDecoder().decode(WorkResponse.self, from: data)
        if let text = work.description?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        return nil
    }

    private func titleCandidates(from rawTitle: String) -> [String] {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var candidates: [String] = []
        if !trimmed.isEmpty {
            candidates.append(trimmed)
        }
        let stripped = stripTrackPrefix(from: trimmed)
        if stripped != trimmed {
            candidates.append(stripped)
        }
        var unique: [String] = []
        for candidate in candidates where !candidate.isEmpty {
            if !unique.contains(candidate) {
                unique.append(candidate)
            }
        }
        return unique
    }

    private func stripTrackPrefix(from title: String) -> String {
        let pattern = "^\\s*\\d+\\s*[-_.]\\s*"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return title
        }
        let range = NSRange(title.startIndex..<title.endIndex, in: title)
        let updated = regex.stringByReplacingMatches(in: title, options: [], range: range, withTemplate: "")
        return updated.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct SearchResponse: Decodable {
        let docs: [SearchDoc]
    }

    private struct SearchDoc: Decodable {
        let key: String?
        let title: String?
        let authorName: [String]?

        enum CodingKeys: String, CodingKey {
            case key
            case title
            case authorName = "author_name"
        }
    }

    private struct WorkResponse: Decodable {
        let description: DescriptionValue?
    }

    private struct DescriptionValue: Decodable {
        let text: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                text = string
                return
            }
            if let object = try? container.decode(DescriptionObject.self) {
                text = object.value
                return
            }
            text = nil
        }
    }

    private struct DescriptionObject: Decodable {
        let value: String?
    }
}
