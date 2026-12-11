import Foundation
import UIKit

/// App-lifetime wiring for opt-in remote logging: where the spools live, what each device reports
/// about itself, and when delivery is attempted. Lines go to the log collector the person runs,
/// tagged `product: audara`. Nothing is sent unless the
/// person turns it on in Diagnostics → Remote Logging.
///
/// Sources:
/// - iPhone: every line `DiagnosticLogStore` records (INFO and ERROR; DEBUG is not sent), plus
///   structured telemetry: timing windows aggregated per operation every
///   5 minutes and on backgrounding (`RemoteTelemetry`), and MetricKit daily reports and
///   crash/hang diagnostics (`RemoteMetricKit`).
/// - Apple Watch: lines from the Watch log snapshots the iPhone already receives
///   (`WatchDiagnosticLogPoller` and the Watch's "send snapshot" button), relayed once each by
///   `RemoteLogWatchRelay` and uploaded as a separate install with the Watch's own model and build.
enum RemoteLogs {
    private static let lock = NSLock()
    private static var started = false
    private static var lastWatchRevision: String?
    private static var periodic: Task<Void, Never>?
    private static var foregroundSince: Date?

    /// How often pending lines are sent while the app runs and uploading is on.
    private static let flushIntervalNanoseconds: UInt64 = 60 * 1_000_000_000

    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("RemoteLogs", isDirectory: true)
    }()

    private static var configurationFile: URL { directory.appendingPathComponent("config.json") }

    static let watchRelay = RemoteLogWatchRelay(
        stateFile: directory
            .appendingPathComponent("watch", isDirectory: true)
            .appendingPathComponent("relay-state.json")
    )

    /// Reads the saved choice and starts delivery if it is on. Safe to call more than once.
    static func startIfNeeded() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !started else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }

        let phoneInfo = phoneDeviceInfo()
        Task.detached(priority: .utility) {
            await RemoteLogUploader.phone.configure(
                directory: directory.appendingPathComponent("iphone", isDirectory: true),
                configurationFile: configurationFile,
                device: phoneInfo
            )
            // The Watch's details arrive with its snapshots; until then the saved ones are used.
            await RemoteLogUploader.watch.configure(
                directory: directory.appendingPathComponent("watch", isDirectory: true),
                configurationFile: configurationFile,
                device: nil
            )
            RemoteTelemetry.enabledDidChange(isEnabled)
            updatePeriodicFlush()
            await flushAll()
        }
    }

    static let phoneEnvironment: PerformanceEnvironment = {
        let info = phoneDeviceInfo()
        return PerformanceEnvironment(
            platform: "iOS",
            osVersion: info.osVersion,
            deviceModel: info.model,
            appVersion: info.appVersion,
            build: info.build,
            provenance: "app",
            sourceRevision: (Bundle.main.url(forResource: "SourceRevision", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "unavailable").trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }()

    /// Closes the timing window (with foreground time so far) and queues it for upload.
    static func closeTelemetryWindow() {
        guard isEnabled else { return }
        let now = Date()
        let foreground = lock.withLock { () -> TimeInterval in
            guard let since = foregroundSince else { return 0 }
            foregroundSince = now
            return now.timeIntervalSince(since)
        }
        RemoteTelemetry.addContext("foreground", seconds: foreground)
        RemoteTelemetry.closeWindow(environment: phoneEnvironment)
    }

    static var isEnabled: Bool { RemoteLogUploader.phone.isEnabled }

    static func configuration() async -> RemoteLogConfiguration {
        await RemoteLogUploader.phone.configuration()
    }

    /// Applies the person's choice to every source and starts or stops periodic delivery.
    static func setConfiguration(_ configuration: RemoteLogConfiguration) async {
        let applied = RemoteLogConfiguration(
            enabled: configuration.isActive,
            serverAddress: configuration.serverAddress
        )
        await RemoteLogUploader.phone.setConfiguration(applied)
        await RemoteLogUploader.watch.setConfiguration(applied)
        RemoteTelemetry.enabledDidChange(applied.isActive)
        if applied.isActive { lock.withLock { foregroundSince = foregroundSince ?? Date() } }
        updatePeriodicFlush()
    }

    static func status() async -> (phone: RemoteLogStatus, watch: RemoteLogStatus) {
        (await RemoteLogUploader.phone.status(), await RemoteLogUploader.watch.status())
    }

    @discardableResult
    static func flushAll(force: Bool = false) async -> (phone: RemoteLogStatus, watch: RemoteLogStatus) {
        let phone = await RemoteLogUploader.phone.flush(force: force)
        let watch = await RemoteLogUploader.watch.flush(force: force)
        return (phone, watch)
    }

    /// Deletes every line not yet sent. Watch lines already relayed are not offered again.
    static func discardPending() async {
        await RemoteLogUploader.phone.discardPending()
        await RemoteLogUploader.watch.discardPending()
    }

    /// Passes the new lines of a Watch log snapshot to the Watch uploader. `reply` is the
    /// snapshot message; the Watch adds `model`, `os`, `appVersion` and `build` to it.
    /// Callable from any thread; the work happens off the caller's thread.
    static func relayWatchSnapshot(_ text: String, reply: [String: Any]) {
        guard RemoteLogUploader.watch.isEnabled, !text.isEmpty else { return }
        let info = RemoteLogDeviceInfo(
            model: (reply["model"] as? String) ?? "watch",
            osVersion: (reply["os"] as? String) ?? "",
            appVersion: (reply["appVersion"] as? String) ?? "",
            build: (reply["build"] as? String) ?? ""
        )
        let revision = reply["sourceRevision"] as? String
        let changed = lock.withLock { () -> Bool in
            guard let revision, revision != "unavailable", revision.count <= 64, revision != lastWatchRevision else { return false }
            lastWatchRevision = revision
            return true
        }
        Task.detached(priority: .utility) {
            await RemoteLogUploader.watch.updateDevice(info)
            if changed, let revision {
                RemoteLogUploader.watch.enqueue("watch.source_revision=" + revision, level: .info, category: "Build")
            }
            for line in watchRelay.newLines(in: text) {
                RemoteLogUploader.watch.enqueue(line.message, level: line.level, category: line.category, time: line.time)
            }
        }
    }

    // MARK: Lifecycle

    /// Sends what is pending in the short grace period iOS gives on backgrounding; no extra
    /// background mode or entitlement. Called from the scene-phase handler.
    @MainActor
    static func handleAppDidBackground() {
        guard isEnabled else { return }
        closeTelemetryWindow()
        lock.withLock { foregroundSince = nil }
        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "remoteLogFlush") {
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
                backgroundTaskID = .invalid
            }
        }
        guard backgroundTaskID != .invalid else { return }

        Task { @MainActor in
            await flushAll(force: true)
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
                backgroundTaskID = .invalid
            }
        }
    }

    static func handleAppDidBecomeActive() {
        lock.withLock { foregroundSince = foregroundSince ?? Date() }
        guard isEnabled else { return }
        Task.detached(priority: .utility) { await flushAll() }
    }

    /// The periodic loop exists only while uploading is on, so an idle switch costs no wake-ups
    /// (Audara keeps running in the background during playback).
    private static func updatePeriodicFlush() {
        let active = isEnabled
        lock.withLock {
            if active, periodic == nil {
                periodic = Task.detached(priority: .utility) {
                    var lastWindow = Date()
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: flushIntervalNanoseconds)
                        if Task.isCancelled { break }
                        // Close the timing window every 5 minutes while the app is on screen
                        // (in the background it is closed once, on backgrounding).
                        if Date().timeIntervalSince(lastWindow) >= RemoteTelemetry.windowSeconds {
                            lastWindow = Date()
                            if lock.withLock({ foregroundSince != nil }), !RemoteTelemetry.aggregator.isEmpty {
                                closeTelemetryWindow()
                            }
                        }
                        await flushAll()
                    }
                }
            } else if !active {
                periodic?.cancel()
                periodic = nil
            }
        }
    }

    private static func phoneDeviceInfo() -> RemoteLogDeviceInfo {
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
        return RemoteLogDeviceInfo(
            model: hardware,
            osVersion: "iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        )
    }
}
