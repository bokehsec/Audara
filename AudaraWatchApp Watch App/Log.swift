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
enum WatchDiagnosticLogSnapshot {
    /// Upper bound on a single snapshot payload. WatchConnectivity `sendMessage`
    /// payloads must stay well under its internal limit, so snapshots carry the
    /// most recent slice of the log rather than the whole buffer.
    static let defaultMaxBytes = 256 * 1024

    /// What the Watch reports about itself with each snapshot, so the iPhone's remote logging
    /// can upload Watch lines as their own device. Watch-only: the iPhone reads these keys in
    /// `RemoteLogs.relayWatchSnapshot` and does not need this declaration.
    static var deviceFields: [String: String] {
        var machine = utsname()
        uname(&machine)
        let model = withUnsafeBytes(of: &machine.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        #if targetEnvironment(simulator)
        let hardware = "simulator-" + (ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? model)
        #else
        let hardware = model
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return [
            "model": hardware,
            "os": "watchOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
            "sourceRevision": (Bundle.main.url(forResource: "SourceRevision", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "unavailable").trimmingCharacters(in: .whitespacesAndNewlines)
        ]
    }
}

final class DiagnosticLogStore {
    static let shared = DiagnosticLogStore()

    private let queue = DispatchQueue(label: "com.audara.watch.diagnostic-log-store", qos: .utility)

    /// Rolling buffer for the Watch's own log. Larger than the old 48 KB so a full
    /// sync/playback session survives, but well below the phone's buffer to respect
    /// the Watch's tighter storage and battery budget.
    private let maxLocalBytes = 512 * 1024
    /// Trimming rewrites the whole file, so only do it once the buffer has overrun by
    /// a meaningful margin rather than on every append.
    private let trimSlackBytes = 64 * 1024

    private let captureEnabledKey = "watch_diagnostic_log_capture_enabled"
    private let localLogURL: URL

    /// Cached on-disk size so the hot append path never re-reads the log file.
    /// Access only from `queue`.
    private var localByteCount: Int?

    /// Persistent write handle for the append path. Opening/closing a `FileHandle`
    /// per log line is expensive on the Watch (steady file I/O from playback-hot
    /// timers). Keeping one handle open and reusing it turns each append into a
    /// single write. Access only from `queue`; invalidated whenever the file is
    /// rewritten (trim) or removed (clear).
    private var writeHandle: FileHandle?

    private init(fileManager: FileManager = .default) {
        let baseURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directoryURL = baseURL.appendingPathComponent("DiagnosticLogs", isDirectory: true)
        try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: nil)
        self.localLogURL = directoryURL.appendingPathComponent("watch.log")
    }

    var isCaptureEnabled: Bool {
        UserDefaults.standard.bool(forKey: captureEnabledKey)
    }

    func enableCaptureByDefaultIfNeeded() {
        guard WatchFeatureFlags.diagnosticsEnabled else { return }
        guard UserDefaults.standard.object(forKey: captureEnabledKey) == nil else { return }
        UserDefaults.standard.set(true, forKey: captureEnabledKey)
        append(category: "capture", level: .info, message: "Diagnostic capture enabled by default")
    }

    func setCaptureEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: captureEnabledKey)
        let state = enabled ? "enabled" : "disabled"
        append(category: "capture", level: .info, message: "Diagnostic capture \(state)")
    }

    func append(category: String, level: DiagnosticLogLevel, message: String) {
        guard isCaptureEnabled else { return }
        let line = "\(Self.timestampFormatter.string(from: Date())) [\(level.rawValue)] [\(category)] \(message)\n"
        queue.async {
            let data = Data(line.utf8)
            do {
                let handle = try self.writeHandleAtEnd()
                let offset = try handle.offset()
                try handle.write(contentsOf: data)
                self.localByteCount = Int(offset) + data.count
                self.trimIfNeeded()
            } catch {
                self.closeWriteHandle()
                NSLog("Failed to append watch diagnostic log: \(error.localizedDescription)")
            }
        }
    }

    /// Returns a write handle positioned at the end of the log, opening (and
    /// creating the file if needed) on first use and reusing it thereafter.
    /// Must be called from `queue`.
    private func writeHandleAtEnd() throws -> FileHandle {
        if let handle = writeHandle { return handle }
        if FileManager.default.fileExists(atPath: localLogURL.path) == false {
            try Data().write(to: localLogURL, options: .atomic)
            localByteCount = 0
        }
        let handle = try FileHandle(forWritingTo: localLogURL)
        try handle.seekToEnd()
        writeHandle = handle
        return handle
    }

    /// Closes and clears the cached write handle. Must be called from `queue`
    /// before any path that rewrites or removes the log file, so the next append
    /// reopens against the new file.
    private func closeWriteHandle() {
        try? writeHandle?.close()
        writeHandle = nil
    }

    func clearLocal() {
        queue.async {
            self.closeWriteHandle()
            try? FileManager.default.removeItem(at: self.localLogURL)
            self.localByteCount = 0
        }
    }

    func localSummary() -> DiagnosticLogSummary {
        queue.sync {
            guard let data = try? Data(contentsOf: localLogURL), !data.isEmpty else {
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
            let values = try? localLogURL.resourceValues(forKeys: [.contentModificationDateKey])
            return DiagnosticLogSummary(
                isEnabled: isCaptureEnabled,
                lineCount: lineCount,
                byteCount: data.count,
                updatedAt: values?.contentModificationDate
            )
        }
    }

    func logText() -> String {
        queue.sync {
            (try? String(contentsOf: localLogURL, encoding: .utf8)) ?? ""
        }
    }

    /// The most recent `maxBytes` of the log, trimmed to a line boundary.
    ///
    /// `sendMessage` payloads are size-limited by WatchConnectivity, so snapshots sent
    /// to the phone must be bounded. Returning the tail keeps the newest (most relevant)
    /// entries. A marker is prepended when older entries were dropped so the exported
    /// log never looks complete when it isn't.
    func logTextTail(maxBytes: Int) -> String {
        queue.sync {
            guard let data = try? Data(contentsOf: localLogURL), !data.isEmpty else { return "" }
            guard data.count > maxBytes else {
                return String(decoding: data, as: UTF8.self)
            }

            var trimmed = data.suffix(from: data.count - maxBytes)
            if let newlineIndex = trimmed.firstIndex(of: 0x0A) {
                trimmed = trimmed.suffix(from: trimmed.index(after: newlineIndex))
            }
            let dropped = data.count - trimmed.count
            let marker = "[... \(dropped) earlier bytes omitted from this snapshot ...]\n"
            return marker + String(decoding: Data(trimmed), as: UTF8.self)
        }
    }

    /// Trim the rolling log back to `maxLocalBytes`. Rewriting the file is expensive,
    /// so this only runs once the buffer has overrun by `trimSlackBytes`, amortising
    /// the cost across many appends instead of re-reading the file on every line.
    ///
    /// Must be called from `queue`.
    private func trimIfNeeded() {
        let currentCount: Int
        if let localByteCount {
            currentCount = localByteCount
        } else {
            guard let size = (try? localLogURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return }
            currentCount = size
        }

        guard currentCount > maxLocalBytes + trimSlackBytes else {
            localByteCount = currentCount
            return
        }

        guard let data = try? Data(contentsOf: localLogURL), data.count > maxLocalBytes else {
            localByteCount = nil
            return
        }

        let startIndex = data.count - maxLocalBytes
        var trimmed = data.suffix(from: startIndex)
        if let newlineIndex = trimmed.firstIndex(of: 0x0A) {
            let nextIndex = trimmed.index(after: newlineIndex)
            trimmed = trimmed.suffix(from: nextIndex)
        }
        let output = Data(trimmed)
        // The atomic write replaces the file, orphaning any open handle. Close it
        // first so the next append reopens against the trimmed file.
        closeWriteHandle()
        do {
            try output.write(to: localLogURL, options: .atomic)
            localByteCount = output.count
        } catch {
            localByteCount = nil
        }
    }

    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

enum Log {
    #if DEBUG
    static var verbose: Bool = true
    #else
    static var verbose: Bool = WatchFeatureFlags.diagnosticsEnabled
    #endif
    private static let logger = Logger(subsystem: "com.audara.app", category: "watch")
    private static let syncLogger = Logger(subsystem: "com.audara.app", category: "watch_sync")
    private static let connLogger = Logger(subsystem: "com.audara.app", category: "watch_connectivity")
    private static let memoryLogger = Logger(subsystem: "com.audara.app", category: "watch_memory")
    private static let audioLogger = Logger(subsystem: "com.audara.app", category: "watch_audio")
    private static let playerUILogger = Logger(subsystem: "com.audara.app", category: "watch_player_ui")

    static func info(_ message: @autoclosure () -> String) {
        guard verbose else { return }
        let message = message()
        DiagnosticLogStore.shared.append(category: "watch", level: .info, message: message)
        logger.log("\(message, privacy: .private)")
    }

    static func error(_ message: @autoclosure () -> String) {
        let message = message()
        DiagnosticLogStore.shared.append(category: "watch", level: .error, message: message)
        logger.error("\(message, privacy: .private)")
    }
    
    static func sync(_ message: @autoclosure () -> String) {
        let message = message()
        DiagnosticLogStore.shared.append(category: "watch_sync", level: .info, message: message)
        syncLogger.log("\(message, privacy: .private)")
    }
    
    static func connectivity(_ message: @autoclosure () -> String) {
        let message = message()
        DiagnosticLogStore.shared.append(category: "watch_connectivity", level: .info, message: message)
        connLogger.log("\(message, privacy: .private)")
    }
    
    static func debug(_ message: @autoclosure () -> String) {
        guard verbose else { return }
        let message = message()
        DiagnosticLogStore.shared.append(category: "watch", level: .debug, message: message)
        logger.debug("\(message, privacy: .private)")
    }

    static func memory(_ message: @autoclosure () -> String) {
        let message = message()
        DiagnosticLogStore.shared.append(category: "watch_memory", level: .info, message: message)
        memoryLogger.log("\(message, privacy: .private)")
    }

    static func audio(_ message: @autoclosure () -> String) {
        let message = message()
        DiagnosticLogStore.shared.append(category: "watch_audio", level: .info, message: message)
        audioLogger.log("\(message, privacy: .private)")
    }

    /// Short description of a WatchConnectivity payload: keys, with sizes for
    /// large values, so logs never stringify libraries or artwork data.
    static func payloadSummary(_ payload: [String: Any]) -> String {
        let parts = payload.keys.sorted().map { key -> String in
            switch payload[key] {
            case let data as Data: return "\(key)=<\(data.count) bytes>"
            case let array as [Any]: return "\(key)=[\(array.count) items]"
            case let dict as [String: Any]: return "\(key)={\(dict.count) keys}"
            case let string as String where string.count > 80: return "\(key)=<\(string.count) chars>"
            case let value?: return "\(key)=\(value)"
            case nil: return key
            }
        }
        return "{" + parts.joined(separator: ", ") + "}"
    }

    static func playerUI(_ message: @autoclosure () -> String) {
        let message = message()
        DiagnosticLogStore.shared.append(category: "watch_player_ui", level: .info, message: message)
        playerUILogger.log("\(message, privacy: .private)")
    }
}
