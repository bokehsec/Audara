import XCTest
@testable import Audara

final class PinePodsAPIClientTests: XCTestCase {
    private let server = URL(string: "http://pinepods.local:8040")!
    private var transport: PinePodsStubTransport!

    override func setUp() {
        transport = PinePodsStubTransport()
    }

    private func client(key: String? = "SECRETKEY", userID: Int? = 2) throws -> PinePodsAPIClient {
        try PinePodsAPIClient(serverURL: server, apiKey: key, userID: userID, transport: transport)
    }

    // MARK: Decoding recorded responses

    func testReturnPodsDecodesFixture() async throws {
        transport.on("GET", "/return_pods/2", body: try PinePodsFixtures.data("return_pods.json", in: self))
        let pods = try await client().returnPods()
        XCTAssertEqual(pods.count, 3)
        XCTAssertEqual(pods[0].podcastID, 2)
        XCTAssertEqual(pods[0].name, "99% Invisible")
        XCTAssertEqual(pods[0].feedURL, "https://feeds.simplecast.com/BqbsxVfO")
    }

    func testPodcastEpisodesDecodesMixedCaseKeys() async throws {
        transport.on("GET", "/podcast_episodes", body: try PinePodsFixtures.data("podcast_episodes.json", in: self))
        let page = try await client().podcastEpisodes(podcastID: 32, limit: 3, offset: 0, filter: .inProgress)
        XCTAssertEqual(page.total, 2345)
        XCTAssertEqual(page.episodes.count, 3)
        let first = page.episodes[0]
        XCTAssertEqual(first.episodeID, 16355)
        XCTAssertEqual(first.title, "AOC chooses the Senate")
        XCTAssertNil(first.listenDuration)
        XCTAssertFalse(first.completed)
        XCTAssertEqual(first.duration, 1540)
        XCTAssertTrue(first.audioURL?.hasSuffix("VMP1889148546.mp3") == true)
        XCTAssertEqual(page.episodes[2].listenDuration, 0)

        let query = URLComponents(url: transport.requests[0].url!, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first { $0.name == "filter" }?.value, "in_progress")
        XCTAssertEqual(query.first { $0.name == "user_id" }?.value, "2")
        XCTAssertEqual(query.first { $0.name == "podcast_id" }?.value, "32")
    }

    func testUserHistoryDecodesLowercaseKeysAndListenDate() async throws {
        transport.on("GET", "/user_history/2", body: try PinePodsFixtures.data("user_history.json", in: self))
        let rows = try await client().userHistory()
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows[0].episodeID, 16345)
        XCTAssertEqual(rows[0].listenDuration, 1715)
        XCTAssertEqual(rows[0].podcastName, "Pivot")
        let expected = ISO8601DateFormatter().date(from: "2026-12-08T22:25:51Z")
        XCTAssertEqual(rows[0].listenDate, expected)
    }

    func testEpisodeMetadataDecodesFixture() async throws {
        transport.on("POST", "/get_episode_metadata", body: try PinePodsFixtures.data("episode_metadata.json", in: self))
        let record = try await client().episodeMetadata(episodeID: 13454)
        XCTAssertEqual(record.episodeID, 13454)
        XCTAssertEqual(record.podcastID, 32)
        XCTAssertEqual(record.feedURL, "https://feeds.megaphone.fm/VMP5705694065")
        XCTAssertEqual(record.duration, 1539)
        XCTAssertEqual(record.listenDuration, 0)
        let body = transport.body(of: transport.requests[0])
        XCTAssertEqual(body["episode_id"] as? Int, 13454)
        XCTAssertEqual(body["user_id"] as? Int, 2)
    }

    func testSkipSegmentsDecodeAndSkippableRule() async throws {
        transport.on("GET", "/episode_skip_segments", body: try PinePodsFixtures.data("episode_skip_segments.json", in: self))
        let marks = try await client().episodeSkipSegments(episodeID: 13454)
        XCTAssertEqual(marks.segments.count, 2)
        XCTAssertEqual(marks.segments[0].startTime, 59.96)
        XCTAssertTrue(marks.segments.allSatisfy(\.isSkippableAd))
        XCTAssertEqual(marks.adAudio?.analyzed?.duration, 1666.429)
        XCTAssertEqual(marks.adAudio?.download, "match")

        let dismissed = PinePodsSkipSegment(segmentID: 1, kind: "ad", startTime: 1, endTime: 2, source: nil, status: "dismissed")
        let silence = PinePodsSkipSegment(segmentID: 2, kind: "silence", startTime: 1, endTime: 2, source: nil, status: "active")
        XCTAssertFalse(dismissed.isSkippableAd)
        XCTAssertFalse(silence.isSkippableAd)
    }

    func testSkipSegmentsWithNoMarks() async throws {
        transport.on("GET", "/episode_skip_segments", body: try PinePodsFixtures.data("episode_skip_segments_none.json", in: self))
        let marks = try await client().episodeSkipSegments(episodeID: 1)
        XCTAssertTrue(marks.segments.isEmpty)
        XCTAssertNil(marks.adAudio)
    }

    func testAIStatusAndDetectAds() async throws {
        transport.on("GET", "/ai_status", json: ["available": true, "transcription_ready": true, "ad_removal_ready": false, "downloads_enabled": true])
        transport.on("POST", "/detect_ads", json: ["status": "accepted"])
        let c = try client()
        let status = try await c.aiStatus()
        XCTAssertEqual(status, PinePodsAIStatus.init(available: true, ready: true, adRemoval: false, downloads: true))
        try await c.detectAds(episodeID: 9, downloadFirst: true)
        let body = transport.body(of: transport.requests(path: "/detect_ads")[0])
        XCTAssertEqual(body["download_first"] as? Bool, true)
        XCTAssertEqual(body["force"] as? Bool, false)
    }

    func testDatesWithFractionsAndZone() {
        let base = ISO8601DateFormatter().date(from: "2026-12-08T22:25:51Z")!
        XCTAssertEqual(PinePodsDate.parse("2026-12-08T22:25:51"), base)
        XCTAssertEqual(PinePodsDate.parse("2026-12-08T22:25:51Z"), base)
        XCTAssertEqual(PinePodsDate.parse("2026-12-08T22:25:51.500")!.timeIntervalSince(base), 0.5, accuracy: 0.001)
        XCTAssertNil(PinePodsDate.parse("not a date"))
        XCTAssertNil(PinePodsDate.parse(nil))
    }

    // MARK: Requests

    func testAuthenticatedCallsCarryKeyInHeader() async throws {
        transport.on("GET", "/get_user", json: ["status": "success", "retrieved_id": 2])
        let id = try await client(userID: nil).getUser()
        XCTAssertEqual(id, 2)
        let request = transport.requests[0]
        XCTAssertEqual(request.value(forHTTPHeaderField: "Api-Key"), "SECRETKEY")
        XCTAssertEqual(request.url?.path, "/api/data/get_user")
    }

    func testCheckSendsNoKey() async throws {
        transport.on("GET", "/api/pinepods_check", json: ["status_code": 200, "pinepods_instance": true])
        let ok = try await client().pinepodsCheck()
        XCTAssertTrue(ok)
        XCTAssertNil(transport.requests[0].value(forHTTPHeaderField: "Api-Key"))
    }

    func testCheckFalseForOtherServers() async throws {
        transport.on("GET", "/api/pinepods_check", json: ["hello": "world"])
        let ok = try await client().pinepodsCheck()
        XCTAssertFalse(ok)
    }

    func testEpisodeIDBareIntegerAndNotFound() async throws {
        transport.on("GET", "/get_episode_id_ep_name", body: Data("16355".utf8))
        let c = try client()
        let url = "https://cdn.example.com/a.mp3?x=1&y=2+3"
        let id = try await c.episodeID(forAudioURL: url)
        XCTAssertEqual(id, 16355)
        let items = URLComponents(url: transport.requests[0].url!, resolvingAgainstBaseURL: false)!.percentEncodedQueryItems!
        XCTAssertEqual(items.first { $0.name == "episode_url" }?.value?.removingPercentEncoding, url)
        XCTAssertFalse(transport.requests[0].url!.absoluteString.contains("&y=2"))

        transport.on("GET", "/get_episode_id_ep_name", status: 404, json: ["error": "not found"])
        let missing = try await c.episodeID(forAudioURL: url)
        XCTAssertNil(missing)
    }

    func testProgressCallBodies() async throws {
        transport.on("POST", "/record_listen_duration", json: ["detail": "ok"])
        transport.on("POST", "/mark_episode_completed", json: ["detail": "ok"])
        transport.on("POST", "/mark_episode_uncompleted", json: ["detail": "ok"])
        let c = try client()
        try await c.recordListenDuration(episodeID: 5, seconds: 123.5, episodeDuration: 1800)
        try await c.markEpisodeCompleted(episodeID: 5)
        try await c.markEpisodeUncompleted(episodeID: 5)
        let listen = transport.body(of: transport.requests[0])
        XCTAssertEqual(listen["listen_duration"] as? Double, 123.5)
        XCTAssertEqual(listen["episode_duration"] as? Double, 1800)
        XCTAssertEqual(listen["is_youtube"] as? Bool, false)
        XCTAssertEqual(listen["user_id"] as? Int, 2)
        XCTAssertEqual(transport.body(of: transport.requests[1])["episode_id"] as? Int, 5)
        XCTAssertEqual(transport.paths, ["record_listen_duration", "mark_episode_completed", "mark_episode_uncompleted"])
    }

    // MARK: Errors

    func testErrorMapping() async throws {
        let c = try client()
        let cases: [(Int, PinePodsAPIError)] = [
            (401, .unauthorized), (403, .forbidden), (404, .notFound),
            (500, .serverUnavailable(status: 500)), (503, .serverUnavailable(status: 503)), (418, .unexpectedStatus(418))
        ]
        for (status, expected) in cases {
            transport.on("GET", "/ai_status", status: status, json: ["error": "x"])
            do {
                _ = try await c.aiStatus()
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? PinePodsAPIError, expected)
            }
        }
    }

    func testTransportAndDecodingErrors() async throws {
        let c = try client()
        transport.failAll(with: URLError(.notConnectedToInternet))
        do { _ = try await c.aiStatus(); XCTFail() } catch {
            XCTAssertEqual(error as? PinePodsAPIError, .transport(.notConnectedToInternet))
            XCTAssertTrue((error as? PinePodsAPIError)?.isTransient == true)
        }
        transport.failAll(with: nil)
        transport.on("GET", "/return_pods/2", body: Data("not json".utf8))
        do { _ = try await c.returnPods(); XCTFail() } catch {
            guard case .decoding = error as? PinePodsAPIError else { return XCTFail("got \(error)") }
        }
    }

    func testInvalidServerURL() {
        XCTAssertThrowsError(try PinePodsAPIClient(serverURL: URL(string: "ftp://x")!, transport: transport))
    }

    func testCallsNeedAUserID() async throws {
        let c = try client(userID: nil)
        do { _ = try await c.returnPods(); XCTFail() } catch {
            XCTAssertEqual(error as? PinePodsAPIError, .unauthorized)
        }
    }

    // MARK: Stream URL and key redaction

    func testStreamURLShapeAndRedaction() throws {
        let c = try client()
        let url = try XCTUnwrap(c.streamURL(episodeID: 13454))
        XCTAssertEqual(url.path, "/api/data/stream/13454")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(items.first { $0.name == "api_key" }?.value, "SECRETKEY")
        XCTAssertEqual(items.first { $0.name == "user_id" }?.value, "2")

        let redacted = PinePodsRedactor.redact(url)
        XCTAssertFalse(redacted.contains("SECRETKEY"))
        XCTAssertTrue(redacted.contains("api_key=<redacted>"))
        XCTAssertTrue(redacted.contains("user_id=2"))
        XCTAssertFalse(PinePodsRedactor.redact("Api-Key: SECRETKEY, next").contains("SECRETKEY"))
        XCTAssertNil(try client(key: nil).streamURL(episodeID: 1))
    }

    func testDecodingErrorsDoNotLeakKeys() async throws {
        transport.on("GET", "/return_pods/2", body: Data("{\"pods\": 1}".utf8))
        do { _ = try await client().returnPods(); XCTFail() } catch {
            XCTAssertFalse(String(describing: error).contains("SECRETKEY"))
        }
    }
}

extension PinePodsAIStatus {
    init(available: Bool, ready: Bool, adRemoval: Bool, downloads: Bool) {
        let json = ["available": available, "transcription_ready": ready, "ad_removal_ready": adRemoval, "downloads_enabled": downloads]
        self = try! JSONDecoder().decode(PinePodsAIStatus.self, from: try! JSONSerialization.data(withJSONObject: json))
    }
}
