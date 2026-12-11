import Foundation
import os

enum DiagnosticLogLevel: String {
    case debug = "DEBUG"
    case info = "INFO"
    case error = "ERROR"
}

struct DiagnosticLogSummary {
    let isEnabled: Bool
    let lineCount: Int
    let byteCount: Int
    let updatedAt: Date?
}

/// Shared limits for Watch → iPhone diagnostic log snapshots.
/// Must stay in sync with the matching declaration in the Watch app's `Log.swift`.
enum WatchDiagnosticLogSnapshot {
    /// Upper bound on a single snapshot payload. WatchConnectivity `sendMessage`
    /// payloads must stay well under its internal limit, so snapshots carry the
    /// most recent slice of the log rather than the whole buffer.
    static let defaultMaxBytes = 256 * 1024
}

final class DiagnosticLogStore {
    static let shared = DiagnosticLogStore()

    private let queue = DispatchQueue(label: "com.audara.diagnostic-log-store", qos: .utility)

    /// Rolling buffer for the iPhone's own log. Sized for a long troubleshooting
    /// session (roughly 15k–20k lines) while staying trivial to write and export.
    private let maxLocalBytes = 2 * 1024 * 1024
    /// Rolling buffer for the most recent Watch snapshot. Must be at least as large
    /// as the Watch's own buffer, otherwise snapshots are silently truncated on arrival.
    private let maxCompanionBytes = 1024 * 1024
    /// Trimming rewrites the whole file, so only do it once the buffer has overrun by
    /// a meaningful margin rather than on every append.
    private let trimSlackBytes = 128 * 1024

    private let captureEnabledKey = "diagnostic_log_capture_enabled"
    private let captureDefaultAppliedKey = "diagnostic_log_capture_default_applied"
    private let localLogURL: URL
    private let companionLogURL: URL

    /// Cached on-disk sizes so the hot append path never re-reads the log file.
    /// Access only from `queue`.
    private var localByteCount: Int?
    private var companionByteCount: Int?

    /// Persistent write handle for the local-log append path. Opening/closing a
    /// `FileHandle` per log line is wasteful I/O from playback-hot paths (e.g. the
    /// 0.2s time observer). Keeping one handle open turns each append into a single
    /// write. Access only from `queue`; invalidated whenever the local file is
    /// rewritten (trim) or removed (clear). Only the local log is appended line by
    /// line — the companion snapshot is written wholesale, so it needs no handle.
    private var localWriteHandle: FileHandle?

    private init(fileManager: FileManager = .default) {
        let baseURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directoryURL = baseURL.appendingPathComponent("DiagnosticLogs", isDirectory: true)
        try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: nil)
        self.localLogURL = directoryURL.appendingPathComponent("iphone.log")
        self.companionLogURL = directoryURL.appendingPathComponent("watch-latest.log")
    }

    var isCaptureEnabled: Bool {
        UserDefaults.standard.bool(forKey: captureEnabledKey)
    }

    /// Arm capture automatically while diagnostics are enabled (including TestFlight) so a
    /// bug hit during testing is already recorded. Applied once; a tester who turns capture
    /// off keeps it off. Mirrors the Watch app's behaviour.
    func enableCaptureByDefaultIfNeeded() {
        guard FeatureFlags.diagnosticsEnabled else { return }
        guard UserDefaults.standard.bool(forKey: captureDefaultAppliedKey) == false else { return }
        UserDefaults.standard.set(true, forKey: captureDefaultAppliedKey)
        UserDefaults.standard.set(true, forKey: captureEnabledKey)
        append("capture", level: .info, message: "Diagnostic capture enabled by default")
    }

    func setCaptureEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: captureEnabledKey)
        UserDefaults.standard.set(true, forKey: captureDefaultAppliedKey)
        let state = enabled ? "enabled" : "disabled"
        append("capture", level: .info, message: "Diagnostic capture \(state)")
    }

    func append(_ category: String, level: DiagnosticLogLevel, message: String) {
        guard isCaptureEnabled else { return }
        let line = "\(Self.timestampFormatter.string(from: Date())) [\(level.rawValue)] [\(category)] \(message)\n"
        appendToLocal(line)
        // Opt-in remote logging sends what capture records, except DEBUG lines.
        // A constant-time no-op unless the person turned it on (see RemoteLogs).
        switch level {
        case .error:
            RemoteLogUploader.phone.enqueue(message, level: .error, category: category)
        case .info:
            RemoteLogUploader.phone.enqueue(message, level: .info, category: category)
        case .debug:
            break
        }
    }

    func storeCompanionSnapshot(deviceName: String, text: String, receivedAt: Date = Date()) {
        let header = "\(Self.timestampFormatter.string(from: receivedAt)) [INFO] [\(deviceName.lowercased())] snapshot_received size=\(text.utf8.count)\n"
        let body = header + text
        queue.async {
            do {
                let data = Data(body.utf8)
                try data.write(to: self.companionLogURL, options: .atomic)
                self.companionByteCount = data.count
                self.trimIfNeededLocked(self.companionLogURL, maxBytes: self.maxCompanionBytes, cachedCount: &self.companionByteCount)
            } catch {
                NSLog("Failed to store companion diagnostic log snapshot: \(error.localizedDescription)")
            }
        }
    }

    func clearLocal() {
        queue.async {
            self.closeLocalWriteHandle()
            try? FileManager.default.removeItem(at: self.localLogURL)
            self.localByteCount = 0
        }
    }

    func clearCompanion() {
        queue.async {
            try? FileManager.default.removeItem(at: self.companionLogURL)
            self.companionByteCount = 0
        }
    }

    func localSummary() -> DiagnosticLogSummary {
        summary(for: localLogURL)
    }

    func companionSummary() -> DiagnosticLogSummary {
        let summary = summary(for: companionLogURL)
        return DiagnosticLogSummary(
            isEnabled: isCaptureEnabled,
            lineCount: summary.lineCount,
            byteCount: summary.byteCount,
            updatedAt: summary.updatedAt
        )
    }

    func localLogText() -> String {
        queue.sync {
            (try? String(contentsOf: localLogURL, encoding: .utf8)) ?? ""
        }
    }

    func companionLogText() -> String {
        queue.sync {
            (try? String(contentsOf: companionLogURL, encoding: .utf8)) ?? ""
        }
    }

    func combinedLogText() -> String {
        let local = localLogText()
        let companion = companionLogText()

        var parts: [String] = []
        parts.append("=== iPhone Diagnostic Log ===\n\(local.isEmpty ? "No captured iPhone log." : local)")
        parts.append("=== Watch Diagnostic Log ===\n\(companion.isEmpty ? "No Watch log received." : companion)")
        return parts.joined(separator: "\n\n")
    }

    /// Which device's log an export should contain.
    enum ExportScope {
        case iPhone
        case watch
        case combined

        var filename: String {
            switch self {
            case .iPhone: return "audara-diagnostic-log-iphone.txt"
            case .watch: return "audara-diagnostic-log-watch.txt"
            case .combined: return "audara-diagnostic-log-combined.txt"
            }
        }
    }

    func prepareExportFile(scope: ExportScope) throws -> URL {
        let text: String
        switch scope {
        case .iPhone: text = localLogText()
        case .watch: text = companionLogText()
        case .combined: text = combinedLogText()
        }

        let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent(scope.filename)
        try text.write(to: exportURL, atomically: true, encoding: .utf8)
        return exportURL
    }

    private func summary(for url: URL) -> DiagnosticLogSummary {
        queue.sync {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                return DiagnosticLogSummary(
                    isEnabled: isCaptureEnabled,
                    lineCount: 0,
                    byteCount: 0,
                    updatedAt: nil
                )
            }

            let lineCount = data.reduce(into: 0) { partialResult, byte in
                if byte == 0x0A {
                    partialResult += 1
                }
            }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            return DiagnosticLogSummary(
                isEnabled: isCaptureEnabled,
                lineCount: lineCount,
                byteCount: data.count,
                updatedAt: values?.contentModificationDate
            )
        }
    }

    private func appendToLocal(_ line: String) {
        let url = localLogURL
        let maxBytes = maxLocalBytes
        queue.async {
            let data = Data(line.utf8)
            do {
                let handle = try self.localWriteHandleAtEnd()
                let offset = try handle.offset()
                try handle.write(contentsOf: data)
                self.localByteCount = Int(offset) + data.count
                self.trimIfNeededLocked(url, maxBytes: maxBytes, cachedCount: &self.localByteCount)
            } catch {
                self.closeLocalWriteHandle()
                NSLog("Failed to append diagnostic log: \(error.localizedDescription)")
            }
        }
    }

    /// Returns a write handle positioned at the end of the local log, opening (and
    /// creating the file if needed) on first use and reusing it thereafter.
    /// Must be called from `queue`.
    private func localWriteHandleAtEnd() throws -> FileHandle {
        if let handle = localWriteHandle { return handle }
        if FileManager.default.fileExists(atPath: localLogURL.path) == false {
            try Data().write(to: localLogURL, options: .atomic)
            localByteCount = 0
        }
        let handle = try FileHandle(forWritingTo: localLogURL)
        try handle.seekToEnd()
        localWriteHandle = handle
        return handle
    }

    /// Closes and clears the cached local write handle. Must be called from `queue`
    /// before any path that rewrites or removes the local log file, so the next
    /// append reopens against the new file.
    private func closeLocalWriteHandle() {
        try? localWriteHandle?.close()
        localWriteHandle = nil
    }

    /// Trim a rolling log back to `maxBytes`. Rewriting the file is expensive, so this
    /// only runs once the buffer has overrun by `trimSlackBytes`, amortising the cost
    /// across many appends instead of re-reading the file on every line.
    ///
    /// Must be called from `queue`.
    private func trimIfNeededLocked(_ url: URL, maxBytes: Int, cachedCount: inout Int?) {
        let currentCount: Int
        if let cachedCount {
            currentCount = cachedCount
        } else {
            guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return }
            currentCount = size
        }

        guard currentCount > maxBytes + trimSlackBytes else {
            cachedCount = currentCount
            return
        }

        guard let data = try? Data(contentsOf: url), data.count > maxBytes else {
            cachedCount = nil
            return
        }

        let startIndex = data.count - maxBytes
        var trimmed = data.suffix(from: startIndex)
        if let newlineIndex = trimmed.firstIndex(of: 0x0A) {
            let nextIndex = trimmed.index(after: newlineIndex)
            trimmed = trimmed.suffix(from: nextIndex)
        }
        let output = Data(trimmed)
        // The atomic write replaces the file, orphaning any open handle. The local
        // log is the only one with a cached handle, so close it first when trimming
        // that file; the next append reopens against the trimmed file.
        if url == localLogURL {
            closeLocalWriteHandle()
        }
        do {
            try output.write(to: url, options: .atomic)
            cachedCount = output.count
        } catch {
            cachedCount = nil
        }
    }

    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

enum AppLog {
    static let app = Logger(subsystem: "com.audara.app", category: "app")
    static let phoneTiming = Logger(subsystem: "com.audara.app", category: "phone_timing")
    static let connectivity = Logger(subsystem: "com.audara.app", category: "connectivity")
    static let startup = Logger(subsystem: "com.audara.app", category: "startup")
    static let refresh = Logger(subsystem: "com.audara.app", category: "refresh")
    static let playback = Logger(subsystem: "com.audara.app", category: "playback")

    // Performance logging categories
    static let uiTiming = Logger(subsystem: "com.audara.app", category: "ui_timing")
    static let interaction = Logger(subsystem: "com.audara.app", category: "interaction")
    static let stateUpdate = Logger(subsystem: "com.audara.app", category: "state_update")
    static let dataAccess = Logger(subsystem: "com.audara.app", category: "data_access")

    static func diagnostic(_ category: String, level: DiagnosticLogLevel = .info, _ message: String) {
        DiagnosticLogStore.shared.append(category, level: level, message: message)
        switch category {
        case "connectivity":
            emit(connectivity, level: level, message: message)
        case "startup":
            emit(startup, level: level, message: message)
        case "refresh":
            emit(refresh, level: level, message: message)
        case "playback":
            emit(playback, level: level, message: message)
        case "ui_timing":
            emit(uiTiming, level: level, message: message)
        case "interaction":
            emit(interaction, level: level, message: message)
        case "state_update":
            emit(stateUpdate, level: level, message: message)
        case "data_access":
            emit(dataAccess, level: level, message: message)
        default:
            emit(app, level: level, message: message)
        }
    }

    private static func emit(_ logger: Logger, level: DiagnosticLogLevel, message: String) {
        switch level {
        case .debug:
            logger.debug("\(message, privacy: .private)")
        case .info:
            logger.info("\(message, privacy: .private)")
        case .error:
            logger.error("\(message, privacy: .private)")
        }
    }
}

extension Logger {
    func info(_ message: String) {
        DiagnosticLogStore.shared.append("logger", level: .info, message: message)
        self.info("\(message, privacy: .private)")
    }
    func debug(_ message: String) {
        DiagnosticLogStore.shared.append("logger", level: .debug, message: message)
        self.debug("\(message, privacy: .private)")
    }
    func error(_ message: String) {
        DiagnosticLogStore.shared.append("logger", level: .error, message: message)
        self.error("\(message, privacy: .private)")
    }
}
