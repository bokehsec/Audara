import XCTest
import CoreData
@testable import Audara

/// Fake PinePods server transport: routes by method and path suffix, records every request.
final class PinePodsStubTransport: PinePodsHTTPTransport, @unchecked Sendable {
    struct Reply { var status: Int = 200; var body: Data = Data() }
    private let lock = NSLock()
    private var routes: [(method: String, suffix: String, reply: Reply)] = []
    private var failing: Error?
    private(set) var requests: [URLRequest] = []

    func on(_ method: String = "GET", _ suffix: String, status: Int = 200, body: Data = Data()) {
        lock.lock(); defer { lock.unlock() }
        routes.removeAll { $0.method == method && $0.suffix == suffix }
        routes.append((method, suffix, Reply(status: status, body: body)))
    }

    func on(_ method: String = "GET", _ suffix: String, status: Int = 200, json: Any) {
        on(method, suffix, status: status, body: try! JSONSerialization.data(withJSONObject: json))
    }

    func failAll(with error: Error?) {
        lock.lock(); failing = error; lock.unlock()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (error, match) = record(request)
        if let error { throw error }
        guard let match else { throw URLError(.cannotFindHost) }
        let response = HTTPURLResponse(url: request.url!, statusCode: match.status, httpVersion: nil, headerFields: nil)!
        return (match.body, response)
    }

    private func record(_ request: URLRequest) -> (Error?, Reply?) {
        lock.lock(); defer { lock.unlock() }
        requests.append(request)
        let match = routes.last { ($0.method) == (request.httpMethod ?? "GET") && (request.url?.path.hasSuffix($0.suffix) ?? false) }
        return (failing, match?.reply)
    }

    func requests(path suffix: String) -> [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { $0.url?.path.hasSuffix(suffix) ?? false }
    }

    func body(of request: URLRequest) -> [String: Any] {
        (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    /// Paths of all requests, in order.
    var paths: [String] {
        lock.lock(); defer { lock.unlock() }
        return requests.compactMap { $0.url?.path.split(separator: "/").last.map(String.init) }
    }
}

enum PinePodsFixtures {
    static func data(_ name: String, in testCase: XCTestCase) throws -> Data {
        let bundle = Bundle(for: type(of: testCase))
        if let url = bundle.url(forResource: name, withExtension: nil) { return try Data(contentsOf: url) }
        let root = try XCTUnwrap(bundle.resourceURL)
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            if url.lastPathComponent == name { return try Data(contentsOf: url) }
        }
        throw XCTSkip("fixture \(name) not bundled")
    }
}

@MainActor
enum PinePodsTestLibrary {
    static func makePodcast(_ context: NSManagedObjectContext, feed: String = "https://feeds.example.com/show", title: String = "The Show") -> Podcast {
        let podcast = Podcast(context: context)
        podcast.id = UUID()
        podcast.feedURL = feed
        podcast.title = title
        podcast.subscribed = Date()
        return podcast
    }

    @discardableResult
    static func makeEpisode(
        _ context: NSManagedObjectContext, in podcast: Podcast,
        title: String = "Episode One", url: String = "https://cdn.example.com/1.mp3",
        pubDate: Date = Date(timeIntervalSince1970: 1_800_000_000), duration: Double = 1800
    ) -> Episode {
        let episode = Episode(context: context)
        episode.id = UUID()
        episode.guid = UUID().uuidString
        episode.title = title
        episode.pubDate = pubDate
        episode.duration = duration
        episode.enclosureURL = url
        episode.dateAdded = Date()
        episode.podcast = podcast
        return episode
    }
}
