import XCTest
@testable import Audara

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Records request bodies and answers with a scripted status.
final class RemoteLogStubProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var responder: ((Data) -> Int)?
    private static var bodies: [Data] = []

    static func reset(_ responder: @escaping (Data) -> Int) {
        lock.withLock {
            self.responder = responder
            bodies = []
        }
    }

    static var received: [[String: Any]] {
        lock.withLock {
            bodies.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        } else {
            body = request.httpBody ?? Data()
        }
        let status = Self.lock.withLock { () -> Int in
            Self.bodies.append(body)
            return Self.responder?(body) ?? 500
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class RemoteLogTests: XCTestCase {
    private let device = RemoteLogDeviceInfo(model: "iPhone17,1", osVersion: "iOS 26", appVersion: "1.0", build: "2")
    private var directories: [URL] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories = []
        super.tearDown()
    }

    private func makeDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("remote-log-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        directories.append(url)
        return url
    }

    private func makeUploader() -> RemoteLogUploader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RemoteLogStubProtocol.self]
        return RemoteLogUploader(urlSession: URLSession(configuration: configuration))
    }

    private func configured(_ root: URL, source: String = "iphone", device: RemoteLogDeviceInfo? = nil) async -> RemoteLogUploader {
        let uploader = makeUploader()
        await uploader.configure(
            directory: root.appendingPathComponent(source),
            configurationFile: root.appendingPathComponent("config.json"),
            device: device ?? self.device
        )
        return uploader
    }

    private let on = RemoteLogConfiguration(enabled: true, serverAddress: "192.168.1.50:8765")

    // MARK: Redaction and validation

    func testRedactsCredentialsAndQueries() {
        let line = RemoteLogRedactor.redact("GET https://me:hunter2@host.example/feed.xml?token=abc&x=1 failed")
        XCTAssertFalse(line.contains("hunter2"))
        XCTAssertFalse(line.contains("token=abc"))
        XCTAssertTrue(line.contains("host.example/feed.xml?<query>"))
        XCTAssertFalse(RemoteLogRedactor.redact("Authorization: Bearer abc.DEF-123").contains("abc.DEF-123"))
        XCTAssertFalse(RemoteLogRedactor.redact("Bearer abc.DEF-123 sent").contains("abc.DEF-123"))
        XCTAssertEqual(RemoteLogRedactor.redact("password=swordfish ok"), "password=<redacted> ok")
    }

    func testEndpointParsing() {
        XCTAssertEqual(RemoteLogConfiguration(serverAddress: "192.168.1.50:8765").endpoint?.absoluteString, "http://192.168.1.50:8765/v1/logs")
        XCTAssertEqual(RemoteLogConfiguration(serverAddress: "https://logs.example/x?y=1").endpoint?.absoluteString, "https://logs.example/v1/logs")
        XCTAssertNil(RemoteLogConfiguration(serverAddress: "").endpoint)
        XCTAssertNil(RemoteLogConfiguration(serverAddress: "ftp://host").endpoint)
        XCTAssertNil(RemoteLogConfiguration(serverAddress: "http://user:pw@host:1").endpoint)
        XCTAssertFalse(RemoteLogConfiguration(enabled: true, serverAddress: "").isActive)
    }

    func testSanitizesFieldsTheCollectorWouldReject() {
        XCTAssertEqual(RemoteLogUploader.sanitizedCategory("watch_sync"), "watch_sync")
        XCTAssertEqual(RemoteLogUploader.sanitizedCategory("ui timing/é"), "ui_timing__")
        XCTAssertEqual(RemoteLogUploader.sanitizedCategory(""), "app")
        XCTAssertEqual(RemoteLogUploader.sanitizedCategory(String(repeating: "a", count: 50)).count, 40)
        XCTAssertEqual(RemoteLogUploader.sanitizedMeta("Rob’s iPhone\n"), "Robs iPhone")
    }

    // MARK: Delivery

    func testOffByDefaultSendsNothing() async {
        RemoteLogStubProtocol.reset { _ in 200 }
        let uploader = await configured(makeDirectory())
        XCTAssertFalse(uploader.isEnabled)
        uploader.enqueue("hello", level: .info, category: "app")
        let status = await uploader.flush(force: true)
        XCTAssertFalse(status.enabled)
        XCTAssertEqual(status.pendingLines, 0)
        XCTAssertTrue(RemoteLogStubProtocol.received.isEmpty)
    }

    func testDeliversRedactedLinesWithProductLevelAndCategory() async throws {
        RemoteLogStubProtocol.reset { _ in 200 }
        let uploader = await configured(makeDirectory())
        await uploader.setConfiguration(on)
        uploader.enqueue("sync failed for https://host/a?token=x", level: .error, category: "watch sync")
        let status = await uploader.flush(force: true)
        XCTAssertEqual(status.pendingLines, 0)
        XCTAssertNil(status.lastError)
        let body = try XCTUnwrap(RemoteLogStubProtocol.received.last)
        XCTAssertEqual(body["product"] as? String, "audara")
        XCTAssertEqual(body["device"] as? String, "iPhone17,1")
        XCTAssertEqual(body["build"] as? String, "2")
        let entry = try XCTUnwrap((body["entries"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["l"] as? String, "error")
        XCTAssertEqual(entry["c"] as? String, "watch_sync")
        XCTAssertEqual(entry["m"] as? String, "sync failed for https://host/a?<query>")
    }

    func testKeepsLinesAndBatchIdWhenServerFails() async throws {
        RemoteLogStubProtocol.reset { _ in 503 }
        let root = makeDirectory()
        let uploader = await configured(root)
        await uploader.setConfiguration(on)
        uploader.enqueue("one", level: .info, category: "app")
        let failed = await uploader.flush(force: true)
        XCTAssertEqual(failed.pendingLines, 1)
        XCTAssertEqual(failed.lastError, "Server answered 503")

        RemoteLogStubProtocol.reset { _ in 200 }
        let sent = await uploader.flush(force: true)
        XCTAssertEqual(sent.pendingLines, 0)
        XCTAssertNotNil(sent.lastSuccess)
    }

    func testRetryReusesBatchId() async throws {
        let root = makeDirectory()
        let uploader = await configured(root)
        RemoteLogStubProtocol.reset { _ in 503 }
        await uploader.setConfiguration(on)
        uploader.enqueue("one", level: .info, category: "app")
        await uploader.flush(force: true)
        let firstID = RemoteLogStubProtocol.received.last?["batch_id"] as? String
        RemoteLogStubProtocol.reset { _ in 200 }
        await uploader.flush(force: true)
        XCTAssertNotNil(firstID)
        XCTAssertEqual(RemoteLogStubProtocol.received.last?["batch_id"] as? String, firstID)
    }

    func testDropsBatchTheServerRejectsAsMalformed() async {
        RemoteLogStubProtocol.reset { _ in 400 }
        let uploader = await configured(makeDirectory())
        await uploader.setConfiguration(on)
        uploader.enqueue("bad", level: .info, category: "app")
        let status = await uploader.flush(force: true)
        XCTAssertEqual(status.pendingLines, 0)
        XCTAssertEqual(status.droppedLines, 1)
        XCTAssertEqual(status.lastError, "Server rejected 1 lines (400)")
    }

    func testSpoolSurvivesRestart() async {
        RemoteLogStubProtocol.reset { _ in 503 }
        let root = makeDirectory()
        let first = await configured(root)
        await first.setConfiguration(on)
        first.enqueue("kept", level: .warn, category: "app")
        await first.flush(force: true)

        RemoteLogStubProtocol.reset { _ in 200 }
        let second = await configured(root)
        XCTAssertTrue(second.isEnabled)
        let status = await second.flush(force: true)
        XCTAssertEqual(status.pendingLines, 0)
        let entries = RemoteLogStubProtocol.received.last?["entries"] as? [[String: Any]]
        XCTAssertEqual(entries?.first?["m"] as? String, "kept")
    }

    func testWatchSourceSharesTheSwitchButIsItsOwnInstall() async throws {
        RemoteLogStubProtocol.reset { _ in 200 }
        let root = makeDirectory()
        let phone = await configured(root)
        await phone.setConfiguration(on)
        let watchDevice = RemoteLogDeviceInfo(model: "Watch7,3", osVersion: "watchOS 26", appVersion: "1.0", build: "2")
        let watch = await configured(root, source: "watch", device: watchDevice)
        XCTAssertTrue(watch.isEnabled)

        phone.enqueue("from phone", level: .info, category: "app")
        watch.enqueue("from watch", level: .info, category: "watch_sync", time: "2026-10-10T10:00:00.000Z")
        await phone.flush(force: true)
        await watch.flush(force: true)
        let bodies = RemoteLogStubProtocol.received
        XCTAssertEqual(bodies.count, 2)
        let phoneBody = try XCTUnwrap(bodies.first { $0["device"] as? String == "iPhone17,1" })
        let watchBody = try XCTUnwrap(bodies.first { $0["device"] as? String == "Watch7,3" })
        XCTAssertNotEqual(phoneBody["install_id"] as? String, watchBody["install_id"] as? String)
        let watchEntry = (watchBody["entries"] as? [[String: Any]])?.first
        XCTAssertEqual(watchEntry?["t"] as? String, "2026-10-10T10:00:00.000Z")
    }

    func testTurningOffDiscardsBufferedLinesAndStopsSending() async {
        RemoteLogStubProtocol.reset { _ in 200 }
        let uploader = await configured(makeDirectory())
        await uploader.setConfiguration(on)
        await uploader.setConfiguration(RemoteLogConfiguration(enabled: false, serverAddress: on.serverAddress))
        uploader.enqueue("after off", level: .info, category: "app")
        await uploader.flush(force: true)
        let sent = RemoteLogStubProtocol.received.flatMap { ($0["entries"] as? [[String: Any]]) ?? [] }
        XCTAssertFalse(sent.contains { $0["m"] as? String == "after off" })
    }

    // MARK: Watch relay

    private func snapshot(_ lines: [String]) -> String { lines.joined(separator: "\n") + "\n" }

    func testWatchRelayParsesLevelsCategoriesAndContinuations() {
        let parsed = RemoteLogWatchRelay.parse(snapshot([
            "[... 100 earlier bytes omitted from this snapshot ...]",
            "2026-10-10T10:00:00.000Z [INFO] [watch_sync] started",
            "2026-10-10T10:00:01.000Z [ERROR] [watch] failed:",
            "  detail on the next line",
            "2026-10-10T10:00:02.000Z [DEBUG] [watch] noisy",
        ]))
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0].line, RemoteLogWatchLine(time: "2026-10-10T10:00:00.000Z", level: .info, category: "watch_sync", message: "started"))
        XCTAssertEqual(parsed[1].line.level, .error)
        XCTAssertEqual(parsed[1].line.message, "failed:\n  detail on the next line")
        XCTAssertFalse(parsed[2].relayed)
    }

    func testWatchRelaySendsOverlappingSnapshotsOnce() {
        let relay = RemoteLogWatchRelay(stateFile: makeDirectory().appendingPathComponent("relay.json"))
        let first = relay.newLines(in: snapshot([
            "2026-10-10T10:00:00.000Z [INFO] [watch] a",
            "2026-10-10T10:00:01.000Z [INFO] [watch] b",
            "2026-10-10T10:00:01.000Z [INFO] [watch] c",
            "2026-10-10T10:00:01.500Z [DEBUG] [watch] skipped",
        ]))
        XCTAssertEqual(first.map(\.message), ["a", "b", "c"])

        let second = relay.newLines(in: snapshot([
            "2026-10-10T10:00:01.000Z [INFO] [watch] b",
            "2026-10-10T10:00:01.000Z [INFO] [watch] c",
            "2026-10-10T10:00:01.500Z [DEBUG] [watch] skipped",
            "2026-10-10T10:00:01.500Z [INFO] [watch] same time as the old newest line",
            "2026-10-10T10:00:02.000Z [ERROR] [watch] d",
        ]))
        XCTAssertEqual(second.map(\.message), ["same time as the old newest line", "d"])
        XCTAssertTrue(relay.newLines(in: snapshot(["2026-10-10T10:00:02.000Z [ERROR] [watch] d"])).isEmpty)
    }

    func testWatchRelayPositionSurvivesRestartAndReset() {
        let file = makeDirectory().appendingPathComponent("relay.json")
        let lines = snapshot(["2026-10-10T10:00:00.000Z [INFO] [watch] a"])
        XCTAssertEqual(RemoteLogWatchRelay(stateFile: file).newLines(in: lines).count, 1)
        let restarted = RemoteLogWatchRelay(stateFile: file)
        XCTAssertTrue(restarted.newLines(in: lines).isEmpty)
        restarted.reset()
        XCTAssertEqual(restarted.newLines(in: lines).count, 1)
    }

    func testWatchRelayDoesNotMoveBackwardsWhenTheWatchClockDoes() {
        let relay = RemoteLogWatchRelay(stateFile: makeDirectory().appendingPathComponent("relay.json"))
        _ = relay.newLines(in: snapshot(["2026-10-10T10:00:05.000Z [INFO] [watch] later"]))
        XCTAssertTrue(relay.newLines(in: snapshot(["2026-10-10T10:00:01.000Z [INFO] [watch] earlier"])).isEmpty)
        XCTAssertEqual(relay.newLines(in: snapshot(["2026-10-10T10:00:06.000Z [INFO] [watch] next"])).map(\.message), ["next"])
    }
}
