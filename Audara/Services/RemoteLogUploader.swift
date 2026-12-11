import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Opt-in delivery of diagnostic-log lines to a self-hosted log collector the person runs
// (batches name `product`). One uploader per source device (iPhone, and the Watch lines
// relayed through it) shares one configuration file; levels and categories come from
// `DiagnosticLogStore`, and batches the server rejects as malformed are dropped instead of
// retried forever.

/// Person-controlled, device-local choice to send diagnostic-log lines to a server the person
/// runs. Stored in Application Support, excluded from device backup, and never part of the
/// data export or iCloud backup, so a restored or new device never inherits permission to upload.
struct RemoteLogConfiguration: Codable, Equatable {
    var enabled = false
    var serverAddress = ""

    /// `host:port`, `http://host:port` or a full URL; anything else is rejected.
    var endpoint: URL? {
        var text = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard var parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil
        else { return nil }
        parts.path = "/v1/logs"
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    var isActive: Bool { enabled && endpoint != nil }
}

struct RemoteLogDeviceInfo: Codable, Equatable {
    var model: String
    var osVersion: String
    var appVersion: String
    var build: String
}

struct RemoteLogStatus: Equatable {
    var enabled = false
    var pendingLines = 0
    var lastSuccess: Date?
    var lastError: String?
    var droppedLines = 0
}

/// Severity understood by the collector (`error`, `warn`, `info`).
enum RemoteLogLevel: String, Codable {
    case error
    case warn
    case info
}

/// One spooled entry: time `t`, message `m`, level `l` and category `c`. Structured telemetry
/// adds kind `k` and detail `d`, a JSON object as text; both are omitted for log
/// lines, so spools written before them still decode and send unchanged.
struct RemoteLogEntry: Codable, Equatable {
    var t: String
    var m: String
    var l: String?
    var c: String?
    var k: String? = nil
    var d: String? = nil

    var approximateBytes: Int {
        let text: Int = m.utf8.count + t.utf8.count
        let labels: Int = (l?.utf8.count ?? 0) + (c?.utf8.count ?? 0) + (k?.utf8.count ?? 0)
        // Detail is sent as an escaped JSON string: allow for the escaping.
        let detail: Int = (d?.utf8.count ?? 0) * 6 / 5
        return text + labels + detail + 40
    }
}

/// Lines are redacted, written to a bounded on-disk spool and uploaded in idempotent batches.
/// Delivery is best effort: when the server is unreachable lines wait on disk (oldest dropped
/// past `maximumSpoolBytes`, counted and reported). Nothing here can block, fail or alter the
/// app's own behavior, and nothing is sent unless the person turned it on.
final class RemoteLogUploader: @unchecked Sendable {
    /// This iPhone's own diagnostic log.
    static let phone = RemoteLogUploader(urlSession: Core.makeSession())
    /// Apple Watch lines relayed through this iPhone; a separate install on the collector.
    static let watch = RemoteLogUploader(urlSession: Core.makeSession())

    static let product = "audara"
    static let maximumSpoolBytes = 5 * 1024 * 1024
    static let batchLineLimit = 500
    static let batchByteLimit = 256 * 1024

    private let lock = NSLock()
    private var enabled = false
    private var buffer: [RemoteLogEntry] = []
    private var drainScheduled = false
    private let core: Core

    init(urlSession: URLSession) { core = Core(urlSession: urlSession) }

    /// Whether the person turned uploading on and gave a valid address.
    var isEnabled: Bool { lock.withLock { enabled } }

    /// Constant-time no-op unless uploading is on. `time` keeps the source's own timestamp
    /// (relayed Watch lines); otherwise the line is stamped now.
    func enqueue(_ message: String, level: RemoteLogLevel, category: String, time: String? = nil) {
        guard isEnabled else { return }
        let stamp = time.flatMap { $0.count <= 40 && !$0.isEmpty ? $0 : nil }
            ?? Self.timestampFormatter.string(from: Date())
        // Redacted when drained, off the caller's thread (log calls come from playback paths).
        let entry = RemoteLogEntry(
            t: stamp,
            m: message,
            l: level.rawValue,
            c: Self.sanitizedCategory(category)
        )
        lock.lock()
        guard enabled else {
            lock.unlock()
            return
        }
        buffer.append(entry)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule {
            // Coalesce bursts: a crash loses at most this delay's worth of lines.
            Task.detached(priority: .utility) { [self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await drain()
            }
        }
    }

    /// Structured telemetry. `detail` must be a JSON object built from
    /// allowlisted fields: it is not passed through the line redactor (which would mangle binary
    /// UUIDs). A detail over the collector's limit is replaced by its size.
    func record(kind: RemoteRecordKind, message: String, level: RemoteLogLevel, category: String, detail: Data) {
        guard isEnabled else { return }
        var line = message
        var text = String(decoding: detail, as: UTF8.self)
        if detail.count > RemoteTelemetry.maximumDetailBytes || !text.hasPrefix("{") {
            line += " (detail omitted: \(detail.count) bytes)"
            text = "{\"omittedBytes\":\(detail.count)}"
        }
        let entry = RemoteLogEntry(
            t: Self.timestampFormatter.string(from: Date()),
            m: line,
            l: level.rawValue,
            c: Self.sanitizedCategory(category),
            k: kind.rawValue,
            d: text
        )
        lock.lock()
        guard enabled else {
            lock.unlock()
            return
        }
        buffer.append(entry)
        let schedule = !drainScheduled
        drainScheduled = true
        lock.unlock()
        if schedule {
            Task.detached(priority: .utility) { [self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await drain()
            }
        }
    }

    private func drain() async {
        let items = lock.withLock { () -> [RemoteLogEntry] in
            let items = buffer
            buffer.removeAll(keepingCapacity: true)
            drainScheduled = false
            return items
        }
        await core.persist(items.map { entry in
            // Telemetry messages are built from fixed vocabulary; log lines are free text.
            guard entry.k == nil else { return entry }
            var redacted = entry
            redacted.m = RemoteLogRedactor.redact(entry.m)
            return redacted
        })
    }

    /// Reads saved configuration and starts accepting lines. Safe to call more than once.
    /// `directory` holds this source's spool and install id; `configurationFile` is shared by
    /// every source so one switch covers them all.
    func configure(directory: URL, configurationFile: URL, device: RemoteLogDeviceInfo?) async {
        await core.configure(directory: directory, configurationFile: configurationFile, device: device)
        let active = await core.configuration.isActive
        lock.withLock { enabled = active }
    }

    /// Updates what the source reports about itself (the Watch's model, OS and build arrive
    /// with each snapshot). Saved so lines spooled before a restart still send with it.
    func updateDevice(_ device: RemoteLogDeviceInfo) async {
        await core.updateDevice(device)
    }

    func configuration() async -> RemoteLogConfiguration { await core.configuration }

    func setConfiguration(_ configuration: RemoteLogConfiguration) async {
        await core.setConfiguration(configuration)
        let nowEnabled = lock.withLock { () -> Bool in
            enabled = configuration.isActive
            if !enabled { buffer.removeAll() }
            return enabled
        }
        if nowEnabled { await flush(force: true) }
    }

    func status() async -> RemoteLogStatus { await core.status() }

    /// Persists buffered lines and uploads what is pending. `force` ignores failure backoff.
    @discardableResult
    func flush(force: Bool = false) async -> RemoteLogStatus {
        await drain()
        return await core.flush(force: force)
    }

    /// Deletes everything not yet uploaded.
    func discardPending() async {
        lock.withLock { buffer.removeAll() }
        await core.discardPending()
    }

    /// The collector accepts `[A-Za-z0-9_.-]{1,40}`; anything else would reject the whole batch.
    static func sanitizedCategory(_ category: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        let cleaned = String(category.prefix(40).map { allowed.contains($0) ? $0 : "_" })
        return cleaned.isEmpty ? "app" : cleaned
    }

    /// The collector accepts printable ASCII of at most 120 characters for device fields.
    static func sanitizedMeta(_ value: String) -> String {
        String(value.unicodeScalars.filter { $0.value >= 0x20 && $0.value <= 0x7E }.prefix(120).map(Character.init))
    }

    static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    // MARK: - Core

    actor Core {
        private(set) var configuration = RemoteLogConfiguration()
        private var directory: URL?
        private var configurationFile: URL?
        private var device: RemoteLogDeviceInfo?
        private var installID = ""
        private let session = UUID().uuidString.lowercased()
        private var spoolLines = 0
        private var dropped = 0
        private var lastSuccess: Date?
        private var lastError: String?
        private var failures = 0
        private var nextAttempt = Date.distantPast
        private var inflightBatch: (id: String, count: Int)?
        private var sending = false
        private let urlSession: URLSession

        init(urlSession: URLSession) { self.urlSession = urlSession }

        nonisolated static func makeSession() -> URLSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 30
            #if !canImport(FoundationNetworking)
            configuration.waitsForConnectivity = false
            #endif
            return URLSession(configuration: configuration)
        }

        private var spoolURL: URL? { directory?.appendingPathComponent("spool.ndjson") }
        private var deviceURL: URL? { directory?.appendingPathComponent("device.json") }

        func configure(directory: URL, configurationFile: URL, device: RemoteLogDeviceInfo?) {
            guard self.directory == nil else { return }
            self.directory = directory
            self.configurationFile = configurationFile
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            #if !os(Linux)
            var excluded = directory.deletingLastPathComponent()
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? excluded.setResourceValues(values)
            excluded = directory
            try? excluded.setResourceValues(values)
            #endif
            installID = loadInstallID(in: directory)
            if let device {
                updateDevice(device)
            } else if let url = deviceURL, let data = try? Data(contentsOf: url) {
                self.device = try? JSONDecoder().decode(RemoteLogDeviceInfo.self, from: data)
            }
            // An unreadable file leaves uploading off: consent is never assumed.
            if let data = try? Data(contentsOf: configurationFile),
               let saved = try? JSONDecoder().decode(RemoteLogConfiguration.self, from: data) {
                configuration = saved
            }
            spoolLines = readSpool().count
        }

        func updateDevice(_ new: RemoteLogDeviceInfo) {
            guard new != device else { return }
            device = new
            if let url = deviceURL, let data = try? JSONEncoder().encode(new) {
                try? data.write(to: url, options: .atomic)
            }
        }

        func setConfiguration(_ new: RemoteLogConfiguration) {
            configuration = new
            if let configurationFile, let data = try? JSONEncoder().encode(new) {
                try? data.write(to: configurationFile, options: .atomic)
            }
            if new.enabled {
                failures = 0
                nextAttempt = .distantPast
            }
        }

        func status() -> RemoteLogStatus {
            RemoteLogStatus(
                enabled: configuration.isActive,
                pendingLines: spoolLines,
                lastSuccess: lastSuccess,
                lastError: lastError,
                droppedLines: dropped
            )
        }

        func persist(_ entries: [RemoteLogEntry]) {
            guard !entries.isEmpty, configuration.enabled, let url = spoolURL else { return }
            let encoder = JSONEncoder()
            var chunk = Data()
            for entry in entries {
                if let data = try? encoder.encode(entry) {
                    chunk.append(data)
                    chunk.append(UInt8(ascii: "\n"))
                }
            }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size + chunk.count <= RemoteLogUploader.maximumSpoolBytes,
               let handle = try? FileHandle(forWritingTo: url) {
                // Common path: append only, no re-read of the backlog.
                defer { try? handle.close() }
                do {
                    try handle.seekToEnd()
                    try handle.write(contentsOf: chunk)
                    spoolLines += entries.count
                    return
                } catch {}
            }
            var lines = readSpool()
            lines.append(contentsOf: entries)
            writeSpool(lines, to: url)
        }

        func discardPending() {
            inflightBatch = nil
            if let url = spoolURL { writeSpool([], to: url) }
        }

        func flush(force: Bool) async -> RemoteLogStatus {
            guard configuration.enabled, let endpoint = configuration.endpoint, !sending else {
                return status()
            }
            if !force && Date() < nextAttempt { return status() }
            sending = true
            defer { sending = false }
            while true {
                let lines = readSpool()
                if lines.isEmpty { break }
                let batch = nextBatch(from: lines)
                do {
                    try await send(batch, to: endpoint)
                    lastError = nil
                    lastSuccess = Date()
                } catch let rejection as RemoteLogHTTPError where rejection.isPermanent {
                    // The server will never accept this batch; retrying it would block every
                    // later line. Drop it, count it and keep going.
                    dropped += batch.count
                    lastError = "Server rejected \(batch.count) lines (\(rejection.status))"
                } catch {
                    failures += 1
                    lastError = Self.describe(error)
                    nextAttempt = Date().addingTimeInterval(min(900, 30 * pow(2, Double(min(failures, 5)))))
                    return status()
                }
                inflightBatch = nil
                failures = 0
                if let url = spoolURL { writeSpool(Array(lines.dropFirst(batch.count)), to: url) }
            }
            return status()
        }

        // MARK: Batching and transport

        private func nextBatch(from lines: [RemoteLogEntry]) -> [RemoteLogEntry] {
            var batch: [RemoteLogEntry] = []
            var bytes = 0
            for line in lines.prefix(inflightBatch?.count ?? RemoteLogUploader.batchLineLimit) {
                bytes += line.approximateBytes
                if !batch.isEmpty && bytes > RemoteLogUploader.batchByteLimit { break }
                batch.append(line)
            }
            // A retry reuses the id and the same leading lines so the server can deduplicate.
            if inflightBatch?.count != batch.count {
                inflightBatch = (UUID().uuidString.lowercased(), batch.count)
            }
            return batch
        }

        private func send(_ batch: [RemoteLogEntry], to endpoint: URL) async throws {
            guard let inflightBatch else { throw URLError(.badURL) }
            let device = self.device ?? RemoteLogDeviceInfo(model: "unknown", osVersion: "", appVersion: "", build: "")
            struct Body: Encodable {
                var product: String
                var install_id: String
                var batch_id: String
                var device: String
                var os: String
                var app: String
                var build: String
                var session: String
                var entries: [RemoteLogEntry]
            }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(
                Body(
                    product: RemoteLogUploader.product,
                    install_id: installID,
                    batch_id: inflightBatch.id,
                    device: RemoteLogUploader.sanitizedMeta(device.model),
                    os: RemoteLogUploader.sanitizedMeta(device.osVersion),
                    app: RemoteLogUploader.sanitizedMeta(device.appVersion),
                    build: RemoteLogUploader.sanitizedMeta(device.build),
                    session: String(session.prefix(8)) + "-" + String(session.suffix(8)),
                    entries: batch
                )
            )
            let (_, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard (200..<300).contains(http.statusCode) else { throw RemoteLogHTTPError(status: http.statusCode) }
        }

        static func describe(_ error: Error) -> String {
            if let http = error as? RemoteLogHTTPError { return "Server answered \(http.status)" }
            return (error as? URLError).map { "Could not reach server (\($0.code.rawValue))" }
                ?? "Upload failed"
        }

        // MARK: Spool

        private func readSpool() -> [RemoteLogEntry] {
            guard let url = spoolURL, let data = try? Data(contentsOf: url) else { return [] }
            let decoder = JSONDecoder()
            return data.split(separator: UInt8(ascii: "\n")).compactMap {
                try? decoder.decode(RemoteLogEntry.self, from: Data($0))
            }
        }

        private func writeSpool(_ lines: [RemoteLogEntry], to url: URL) {
            let encoder = JSONEncoder()
            var encoded = lines.compactMap { try? encoder.encode($0) }
            var size = encoded.reduce(0) { $0 + $1.count + 1 }
            if size > RemoteLogUploader.maximumSpoolBytes {
                var removed = 0
                while size > RemoteLogUploader.maximumSpoolBytes * 3 / 4, !encoded.isEmpty {
                    size -= encoded.removeFirst().count + 1
                    removed += 1
                }
                dropped += removed
                inflightBatch = nil
            }
            var data = Data()
            for line in encoded {
                data.append(line)
                data.append(UInt8(ascii: "\n"))
            }
            do {
                try data.write(to: url, options: .atomic)
                spoolLines = encoded.count
            } catch {
                lastError = "Could not save pending logs"
            }
        }

        private func loadInstallID(in directory: URL) -> String {
            let file = directory.appendingPathComponent("install-id")
            if let text = try? String(contentsOf: file, encoding: .utf8) {
                let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if id.count >= 8 { return id }
            }
            let id = UUID().uuidString.lowercased()
            try? id.write(to: file, atomically: true, encoding: .utf8)
            return id
        }
    }
}

struct RemoteLogHTTPError: Error {
    var status: Int
    /// Malformed or oversized batches: the collector answers the same way on every retry.
    var isPermanent: Bool { status == 400 || status == 413 }
}
