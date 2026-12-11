import XCTest
@testable import Audara

/// Timing aggregation, report shape the collector reads, MetricKit stack
/// reduction and structured delivery through the opt-in uploader.
final class RemoteTelemetryTests: XCTestCase {
    private let environment = PerformanceEnvironment(
        platform: "iOS", osVersion: "iOS 26.0.0", deviceModel: "iPhone17,1",
        appVersion: "1.0", build: "7", provenance: "app"
    )
    private var directories: [URL] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories = []
        super.tearDown()
    }

    // MARK: Aggregation

    func testAggregatesPerOperationWithHistogramOutcomesAndBudget() throws {
        let aggregator = PerformanceAggregator(now: Date(timeIntervalSince1970: 1_000))
        aggregator.record("screen.home", seconds: 0.08, budgetMs: 400)
        aggregator.record("screen.home", seconds: 0.45, budgetMs: 400)
        aggregator.record("screen.home", seconds: 2, outcome: .cancelled, budgetMs: 400)
        aggregator.record("item.ready.podcast", seconds: 0.9, outcome: .failure)
        aggregator.record("podcast.refreshAll", seconds: 3, items: 12)

        let report = try XCTUnwrap(aggregator.drain(now: Date(timeIntervalSince1970: 1_300), environment: environment))
        XCTAssertEqual(report.source, "activity")
        XCTAssertEqual(report.end.timeIntervalSince(report.begin), 300)
        XCTAssertEqual(report.operations.map(\.operation), ["item.ready.podcast", "podcast.refreshAll", "screen.home"])

        let home = try XCTUnwrap(report.operations.first { $0.operation == "screen.home" })
        XCTAssertEqual(home.count, 3)
        XCTAssertEqual(home.durationSamples, 3)
        XCTAssertEqual(home.outcomes, ["success": 2, "cancelled": 1])
        // Bounds 0.001 0.005 0.01 0.05 0.1 0.5 1 5 10 60 >60: 0.08 → ≤0.1, 0.45 → ≤0.5, 2 → ≤5.
        XCTAssertEqual(home.histogram.buckets, [0, 0, 0, 0, 1, 1, 0, 1, 0, 0, 0])
        XCTAssertEqual(home.overBudget, 2)
        XCTAssertEqual(home.maxMs, 2000, accuracy: 0.001)
        XCTAssertEqual(home.meanMs, (80 + 450 + 2000) / 3, accuracy: 0.001)

        XCTAssertEqual(report.operations.first { $0.operation == "podcast.refreshAll" }?.work["items"], 12)
        XCTAssertEqual(report.operations.first { $0.operation == "item.ready.podcast" }?.outcomes["failure"], 1)
    }

    func testDrainStartsANewWindowAndSkipsEmptyOnes() {
        let aggregator = PerformanceAggregator()
        XCTAssertNil(aggregator.drain(environment: environment))
        aggregator.addContext("foreground", seconds: 0.5)
        XCTAssertNil(aggregator.drain(environment: environment), "under a second of context only is not worth sending")
        aggregator.record("tab.home", seconds: 0.02)
        XCTAssertNotNil(aggregator.drain(environment: environment))
        XCTAssertTrue(aggregator.isEmpty)
        XCTAssertNil(aggregator.drain(environment: environment))
    }

    func testRejectsFreeTextNamesAndCapsOperations() throws {
        let aggregator = PerformanceAggregator()
        aggregator.record("screen.My Podcast Title", seconds: 0.1)
        aggregator.record("https://host/feed?token=x", seconds: 0.1)
        aggregator.record("", seconds: 0.1)
        for index in 0..<(PerformanceAggregator.maximumOperations + 5) {
            aggregator.record("op.\(index)", seconds: 0.01)
        }
        aggregator.record("op.0", seconds: 0.01) // existing operations keep counting at the cap
        let report = try XCTUnwrap(aggregator.drain(environment: environment))
        XCTAssertEqual(report.operations.count, PerformanceAggregator.maximumOperations)
        XCTAssertEqual(report.dropped["invalidPayload"], 3)
        XCTAssertEqual(report.dropped["capacity"], 5)
        XCTAssertEqual(report.operations.first { $0.operation == "op.0" }?.count, 2)
        XCTAssertFalse(report.operations.contains { $0.operation.contains(" ") || $0.operation.contains("/") })
    }

    func testNonFiniteAndNegativeDurationsAreClamped() throws {
        let aggregator = PerformanceAggregator()
        aggregator.record("screen.home", seconds: -1)
        aggregator.record("screen.home", seconds: .nan)
        let op = try XCTUnwrap(aggregator.drain(environment: environment)?.operations.first)
        XCTAssertEqual(op.histogram.buckets.first, 2)
        XCTAssertEqual(op.maxMs, 0)
    }

    /// The fields the collector's `read.py perf` reads must be present with the expected types.
    func testReportJSONMatchesTheCollectorShape() throws {
        let aggregator = PerformanceAggregator()
        aggregator.record("tab.podcasts", seconds: 0.03, budgetMs: 100)
        aggregator.addContext("foreground", seconds: 42)
        let report = try XCTUnwrap(aggregator.drain(environment: environment))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: RemoteTelemetry.encode(report)) as? [String: Any])
        XCTAssertEqual(json["source"] as? String, "activity")
        XCTAssertEqual((json["contextSeconds"] as? [String: Double])?["foreground"], 42)
        XCTAssertEqual((json["environment"] as? [String: Any])?["build"] as? String, "7")
        let op = try XCTUnwrap((json["operations"] as? [[String: Any]])?.first)
        XCTAssertEqual(op["operation"] as? String, "tab.podcasts")
        XCTAssertEqual(op["coverage"] as? String, "native")
        XCTAssertEqual(op["count"] as? Int, 1)
        XCTAssertEqual((op["histogram"] as? [String: Any])?["buckets"] as? [Int], [0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(op["outcomes"] as? [String: Int], ["success": 1])
        XCTAssertNotNil(op["maxMs"] as? Double)
        XCTAssertLessThan(try RemoteTelemetry.encode(report).count, RemoteTelemetry.maximumDetailBytes)
    }

    func testSummaryNamesTheSlowestOperationsWithExactTimes() throws {
        let aggregator = PerformanceAggregator(now: Date(timeIntervalSince1970: 0))
        aggregator.record("screen.podcastDetail", seconds: 0.9)
        aggregator.record("screen.podcastDetail", seconds: 0.3)
        aggregator.record("tab.home", seconds: 0.02)
        aggregator.record("item.ready.podcast", seconds: 4, outcome: .failure)
        let report = try XCTUnwrap(aggregator.drain(now: Date(timeIntervalSince1970: 300), environment: environment))
        let summary = PerformanceAggregator.summary(of: report)
        XCTAssertTrue(summary.hasPrefix("perf activity window 5m, 3 operations, 4 calls, 1 failed"), summary)
        XCTAssertTrue(summary.contains("item.ready.podcast n=1 mean=4000ms max=4000ms; screen.podcastDetail n=2 mean=600ms max=900ms"), summary)
    }

    func testBackgroundCrossingCountsOutcomeWithoutInventingAStallDuration() throws {
        let aggregator = PerformanceAggregator()
        aggregator.record("playlist.resolve.watchEligibility.main", seconds: 900, outcome: .incomplete,
                          budgetMs: 16, includeDuration: false, work: ["backgroundCrossings": 1, "mainCalls": 1])
        let op = try XCTUnwrap(aggregator.drain(environment: environment)?.operations.first)
        XCTAssertEqual(op.count, 1)
        XCTAssertEqual(op.outcomes, ["incomplete": 1])
        XCTAssertEqual(op.durationSamples, 0)
        XCTAssertEqual(op.histogram.buckets.reduce(0, +), 0)
        XCTAssertEqual(op.maxMs, 0)
        XCTAssertEqual(op.budgetSamples, 0)
        XCTAssertEqual(op.work["backgroundCrossings"], 1)
    }

    func testBudgetCoverageAndCounterAllowlistAreExplicit() throws {
        let aggregator = PerformanceAggregator()
        aggregator.record("playlist.resolve.readiness.background", seconds: 0.03, work: ["mainCalls": 0, "backgroundCalls": 1, "secret title": 1])
        aggregator.record("playlist.resolve.readiness.background", seconds: 0.04, budgetMs: 16)
        let op = try XCTUnwrap(aggregator.drain(environment: environment)?.operations.first)
        XCTAssertEqual(op.budgetSamples, 1)
        XCTAssertEqual(op.overBudget, 1)
        XCTAssertEqual(op.work["backgroundCalls"], 1)
        XCTAssertNil(op.work["secret title"])
        XCTAssertEqual(PerformanceReport.instrumentationVersion, 2)
    }

    func testSourceRevisionSurvivesCollectorCompatibleEncoding() throws {
        var env = environment
        env.sourceRevision = "abc123-dirty"
        let aggregator = PerformanceAggregator()
        aggregator.record("screen.home", seconds: 0.01)
        let report = try XCTUnwrap(aggregator.drain(environment: env))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: RemoteTelemetry.encode(report)) as? [String: Any])
        XCTAssertEqual((json["environment"] as? [String: Any])?["sourceRevision"] as? String, "abc123-dirty")
        XCTAssertEqual(json["schema"] as? Int, 1)
    }

    // MARK: MetricKit

    func testAttributedFramesFollowTheAttributedThreadAndHeaviestBranch() throws {
        let tree: [String: Any] = [
            "callStacks": [
                ["threadAttributed": false, "callStackRootFrames": [["binaryName": "Other", "offsetIntoBinaryTextSegment": 1]]],
                ["threadAttributed": true, "callStackRootFrames": [[
                    "binaryName": "Audara", "binaryUUID": "ABC-123", "offsetIntoBinaryTextSegment": 100, "address": 4096, "sampleCount": 5,
                    "subFrames": [
                        ["binaryName": "UIKitCore", "offsetIntoBinaryTextSegment": 7, "sampleCount": 1],
                        ["binaryName": "SwiftUI", "offsetIntoBinaryTextSegment": 9, "sampleCount": 4],
                    ],
                ]]],
            ],
        ]
        let frames = RemoteDiagnosticStack.attributedFrames(from: try JSONSerialization.data(withJSONObject: tree))
        XCTAssertEqual(frames.map(\.binary), ["Audara", "SwiftUI"])
        XCTAssertEqual(frames.first?.uuid, "ABC-123")
        XCTAssertEqual(frames.first?.offset, 100)
        XCTAssertTrue(RemoteDiagnosticStack.attributedFrames(from: Data("not json".utf8)).isEmpty)
    }

    func testDiagnosticSummaryAndRedaction() {
        var report = RemoteDiagnostic(kind: .hang, begin: Date(), end: Date())
        report.build = "7"
        report.hangSeconds = 2.5
        report.frames = [.init(binary: "libsystem", uuid: nil, offset: 1, address: nil),
                         .init(binary: "Audara", uuid: nil, offset: 4242, address: nil)]
        XCTAssertEqual(report.summary, "hang build 7, hang 2.5s, at Audara+4242")
        XCTAssertEqual(report.level, .warn)
        let cleaned = RemoteDiagnostic.clean("failed GET https://host/feed.xml?token=secret")
        XCTAssertFalse(cleaned?.contains("secret") ?? true)
        XCTAssertNil(RemoteDiagnostic.clean(""))
    }

    // MARK: Delivery

    private func makeUploader() async -> RemoteLogUploader {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-telemetry-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        directories.append(root)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RemoteLogStubProtocol.self]
        let uploader = RemoteLogUploader(urlSession: URLSession(configuration: configuration))
        await uploader.configure(
            directory: root.appendingPathComponent("iphone"),
            configurationFile: root.appendingPathComponent("config.json"),
            device: RemoteLogDeviceInfo(model: "iPhone17,1", osVersion: "iOS 26", appVersion: "1.0", build: "7")
        )
        return uploader
    }

    func testStructuredRecordsSendKindAndDetailAlongsideLogLines() async throws {
        RemoteLogStubProtocol.reset { _ in 200 }
        let uploader = await makeUploader()
        uploader.record(kind: .perf, message: "ignored while off", level: .info, category: "Performance", detail: Data("{}".utf8))
        await uploader.setConfiguration(RemoteLogConfiguration(enabled: true, serverAddress: "192.168.1.50:8765"))

        let aggregator = PerformanceAggregator()
        aggregator.record("screen.home", seconds: 0.2)
        let report = try XCTUnwrap(aggregator.drain(environment: environment))
        uploader.enqueue("plain line", level: .info, category: "app")
        uploader.record(kind: .perf, message: PerformanceAggregator.summary(of: report), level: .info,
                        category: "Performance", detail: try RemoteTelemetry.encode(report))
        let status = await uploader.flush(force: true)
        XCTAssertEqual(status.pendingLines, 0)

        let entries = RemoteLogStubProtocol.received.flatMap { ($0["entries"] as? [[String: Any]]) ?? [] }
        XCTAssertEqual(entries.count, 2)
        let line = try XCTUnwrap(entries.first { $0["m"] as? String == "plain line" })
        XCTAssertNil(line["k"], "log lines carry no kind, as before")
        XCTAssertNil(line["d"])
        let perf = try XCTUnwrap(entries.first { $0["k"] as? String == "perf" })
        XCTAssertEqual(perf["c"] as? String, "Performance")
        // The collector requires `d` to be a JSON object sent as a string.
        let detailText = try XCTUnwrap(perf["d"] as? String)
        let detail = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(detailText.utf8)) as? [String: Any])
        XCTAssertEqual(detail["source"] as? String, "activity")
        XCTAssertFalse(entries.contains { $0["m"] as? String == "ignored while off" })
    }

    func testOversizedOrNonObjectDetailIsReplacedBySize() async throws {
        RemoteLogStubProtocol.reset { _ in 200 }
        let uploader = await makeUploader()
        await uploader.setConfiguration(RemoteLogConfiguration(enabled: true, serverAddress: "192.168.1.50:8765"))
        let big = Data(("{\"x\":\"" + String(repeating: "a", count: RemoteTelemetry.maximumDetailBytes) + "\"}").utf8)
        uploader.record(kind: .diagnostic, message: "hang build 7", level: .warn, category: "MetricKit", detail: big)
        uploader.record(kind: .metrics, message: "metrics", level: .info, category: "MetricKit", detail: Data("[1]".utf8))
        await uploader.flush(force: true)
        let entries = RemoteLogStubProtocol.received.flatMap { ($0["entries"] as? [[String: Any]]) ?? [] }
        XCTAssertEqual(entries.count, 2)
        for entry in entries {
            let detail = try XCTUnwrap(entry["d"] as? String)
            XCTAssertTrue(detail.hasPrefix("{\"omittedBytes\":"), detail)
            XCTAssertTrue((entry["m"] as? String)?.contains("detail omitted") ?? false)
        }
    }

    func testSpoolEntriesWithoutKindStillDecode() throws {
        let old = Data(#"{"t":"2026-10-01T00:00:00.000Z","m":"hello","l":"info","c":"app"}"#.utf8)
        let entry = try JSONDecoder().decode(RemoteLogEntry.self, from: old)
        XCTAssertNil(entry.k)
        XCTAssertNil(entry.d)
        let encoded = try XCTUnwrap(String(data: JSONEncoder().encode(entry), encoding: .utf8))
        XCTAssertFalse(encoded.contains("\"k\""))
    }
}
