import Foundation
import MetricKit
import UIKit

/// MetricKit delivery for remote telemetry. Subscribes only while Remote Logging
/// is on and keeps nothing locally: daily usage reports become `perf` (source `metrickit`) and
/// `metrics` records, and crash, hang, CPU/disk-exception and slow-launch reports become
/// `diagnostic` records with the attributed thread's frames for `atos`. MetricKit delivers at
/// most daily on a real device (diagnostics delivered separately, immediately on iOS 15+) and never on a simulator.
final class RemoteMetricKit: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = RemoteMetricKit()
    private let lock = NSLock()
    private var subscribed = false

    func setActive(_ active: Bool) {
        let change = lock.withLock { () -> Bool in
            guard subscribed != active else { return false }
            subscribed = active
            return true
        }
        guard change else { return }
        if active { MXMetricManager.shared.add(self) } else { MXMetricManager.shared.remove(self) }
    }

    // MARK: Daily metrics

    func didReceive(_ payloads: [MXMetricPayload]) {
        guard RemoteTelemetry.isEnabled else { return }
        for payload in payloads.prefix(16) {
            let identity = UUID().uuidString.lowercased()
            let usage = Self.usageReport(payload, identity: identity)
            RemoteTelemetry.send(.perf, "perf daily OS report build \(usage.environment.build ?? "?")",
                                 category: "MetricKit", detail: usage)
            let extras = Self.extras(payload, identity: identity)
            RemoteTelemetry.send(.metrics, extras.summary, level: extras.hasAbnormalExits ? .warn : .info,
                                 category: "MetricKit", detail: extras)
        }
    }

    /// CPU, GPU, disk, network and foreground/background/audio time in the collector's `perf`
    /// daily-report shape. The build is the one that ran that day, not the one uploading it.
    static func usageReport(_ payload: MXMetricPayload, identity: String) -> PerformanceReport {
        let metadata = payload.metaData
        var report = PerformanceReport(
            source: "metrickit",
            identity: identity,
            begin: payload.timeStampBegin,
            end: payload.timeStampEnd,
            environment: PerformanceEnvironment(
                platform: "iOS",
                osVersion: metadata?.osVersion,
                deviceModel: metadata?.deviceType,
                appVersion: payload.latestApplicationVersion,
                build: metadata?.applicationBuildVersion,
                provenance: "metrickit"
            )
        )
        report.mixedBuilds = payload.includesMultipleApplicationVersions
        report.partial = false
        func seconds(_ value: Measurement<UnitDuration>?) -> PerformanceMetricValue {
            PerformanceMetricValue(value?.converted(to: .seconds).value, unit: "seconds")
        }
        func bytes(_ value: Measurement<UnitInformationStorage>?) -> PerformanceMetricValue {
            PerformanceMetricValue(value?.converted(to: .bytes).value, unit: "bytes")
        }
        report.metrics = [
            "cpuSeconds": seconds(payload.cpuMetrics?.cumulativeCPUTime),
            "gpuSeconds": seconds(payload.gpuMetrics?.cumulativeGPUTime),
            "logicalWriteBytes": bytes(payload.diskIOMetrics?.cumulativeLogicalWrites),
            "wifiUploadBytes": bytes(payload.networkTransferMetrics?.cumulativeWifiUpload),
            "wifiDownloadBytes": bytes(payload.networkTransferMetrics?.cumulativeWifiDownload),
            "cellularUploadBytes": bytes(payload.networkTransferMetrics?.cumulativeCellularUpload),
            "cellularDownloadBytes": bytes(payload.networkTransferMetrics?.cumulativeCellularDownload),
            "foregroundSeconds": seconds(payload.applicationTimeMetrics?.cumulativeForegroundTime),
            "backgroundSeconds": seconds(payload.applicationTimeMetrics?.cumulativeBackgroundTime),
            "backgroundAudioSeconds": seconds(payload.applicationTimeMetrics?.cumulativeBackgroundAudioTime),
        ]
        return report
    }

    static func extras(_ payload: MXMetricPayload, identity: String) -> RemoteMetricExtras {
        let metadata = payload.metaData
        var extras = RemoteMetricExtras(identity: identity, begin: payload.timeStampBegin, end: payload.timeStampEnd)
        extras.appVersion = payload.latestApplicationVersion
        extras.build = metadata?.applicationBuildVersion
        extras.os = metadata?.osVersion
        extras.device = metadata?.deviceType
        if let memory = payload.memoryMetrics {
            extras.peakMemoryBytes = memory.peakMemoryUsage.converted(to: .bytes).value
            extras.averageSuspendedMemoryBytes = memory.averageSuspendedMemory.averageMeasurement.converted(to: .bytes).value
        }
        if let launch = payload.applicationLaunchMetrics {
            extras.timeToFirstDraw = buckets(launch.histogrammedTimeToFirstDraw)
            extras.optimizedTimeToFirstDraw = buckets(launch.histogrammedOptimizedTimeToFirstDraw)
            extras.resumeTime = buckets(launch.histogrammedApplicationResumeTime)
        }
        if let responsiveness = payload.applicationResponsivenessMetrics {
            extras.hangTime = buckets(responsiveness.histogrammedApplicationHangTime)
        }
        extras.scrollHitchTimeRatio = payload.animationMetrics?.scrollHitchTimeRatio.value
        extras.averagePixelLuminance = payload.displayMetrics?.averagePixelLuminance?.averageMeasurement.value
        if let exits = payload.applicationExitMetrics {
            let foreground = exits.foregroundExitData
            extras.foregroundExits = [
                "normal": foreground.cumulativeNormalAppExitCount,
                "memoryLimit": foreground.cumulativeMemoryResourceLimitExitCount,
                "badAccess": foreground.cumulativeBadAccessExitCount,
                "abnormal": foreground.cumulativeAbnormalExitCount,
                "illegalInstruction": foreground.cumulativeIllegalInstructionExitCount,
                "watchdog": foreground.cumulativeAppWatchdogExitCount,
            ].filter { $0.value > 0 }
            let background = exits.backgroundExitData
            extras.backgroundExits = [
                "normal": background.cumulativeNormalAppExitCount,
                "memoryLimit": background.cumulativeMemoryResourceLimitExitCount,
                "cpuLimit": background.cumulativeCPUResourceLimitExitCount,
                "memoryPressure": background.cumulativeMemoryPressureExitCount,
                "badAccess": background.cumulativeBadAccessExitCount,
                "abnormal": background.cumulativeAbnormalExitCount,
                "illegalInstruction": background.cumulativeIllegalInstructionExitCount,
                "watchdog": background.cumulativeAppWatchdogExitCount,
                "lockedFile": background.cumulativeSuspendedWithLockedFileExitCount,
                "taskTimeout": background.cumulativeBackgroundTaskAssertionTimeoutExitCount,
            ].filter { $0.value > 0 }
        }
        return extras
    }

    private static func buckets(_ histogram: MXHistogram<UnitDuration>) -> [RemoteHistogramBucket] {
        var result: [RemoteHistogramBucket] = []
        // MetricKit buckets are narrow; keep populated ones, bounded for the detail cap.
        for case let bucket as MXHistogramBucket<UnitDuration> in histogram.bucketEnumerator where bucket.bucketCount > 0 {
            guard result.count < 128 else { break }
            result.append(RemoteHistogramBucket(
                start: bucket.bucketStart.converted(to: .seconds).value,
                end: bucket.bucketEnd.converted(to: .seconds).value,
                count: bucket.bucketCount
            ))
        }
        return result
    }

    // MARK: Diagnostics

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard RemoteTelemetry.isEnabled else { return }
        for payload in payloads.prefix(16) {
            var reports: [RemoteDiagnostic] = []
            for crash in (payload.crashDiagnostics ?? []).prefix(16) {
                var report = base(.crash, crash, payload)
                report.exceptionType = crash.exceptionType?.intValue
                report.exceptionCode = crash.exceptionCode?.intValue
                report.signal = crash.signal?.intValue
                report.terminationReason = RemoteDiagnostic.clean(crash.terminationReason)
                if let reason = crash.exceptionReason {
                    report.objcException = RemoteDiagnostic.clean(
                        "\(reason.exceptionName) (\(reason.className)): \(reason.composedMessage)"
                    )
                }
                reports.append(report)
            }
            for hang in (payload.hangDiagnostics ?? []).prefix(16) {
                var report = base(.hang, hang, payload)
                report.hangSeconds = hang.hangDuration.converted(to: .seconds).value
                reports.append(report)
            }
            for cpu in (payload.cpuExceptionDiagnostics ?? []).prefix(8) {
                var report = base(.cpuException, cpu, payload)
                report.cpuSeconds = cpu.totalCPUTime.converted(to: .seconds).value
                report.sampledSeconds = cpu.totalSampledTime.converted(to: .seconds).value
                reports.append(report)
            }
            for disk in (payload.diskWriteExceptionDiagnostics ?? []).prefix(8) {
                var report = base(.diskWriteException, disk, payload)
                report.writtenBytes = disk.totalWritesCaused.converted(to: .bytes).value
                reports.append(report)
            }
            for launch in (payload.appLaunchDiagnostics ?? []).prefix(8) {
                var report = base(.launch, launch, payload)
                report.launchSeconds = launch.launchDuration.converted(to: .seconds).value
                reports.append(report)
            }
            for report in reports {
                RemoteTelemetry.send(.diagnostic, report.summary, level: report.level,
                                     category: "MetricKit", detail: report)
            }
        }
    }

    private func base(_ kind: RemoteDiagnostic.Kind, _ diagnostic: MXDiagnostic, _ payload: MXDiagnosticPayload) -> RemoteDiagnostic {
        var report = RemoteDiagnostic(kind: kind, begin: payload.timeStampBegin, end: payload.timeStampEnd)
        report.appVersion = diagnostic.applicationVersion
        report.build = diagnostic.metaData.applicationBuildVersion
        report.os = diagnostic.metaData.osVersion
        report.device = diagnostic.metaData.deviceType
        let stack: MXCallStackTree?
        switch diagnostic {
        case let value as MXCrashDiagnostic: stack = value.callStackTree
        case let value as MXHangDiagnostic: stack = value.callStackTree
        case let value as MXCPUExceptionDiagnostic: stack = value.callStackTree
        case let value as MXDiskWriteExceptionDiagnostic: stack = value.callStackTree
        case let value as MXAppLaunchDiagnostic: stack = value.callStackTree
        default: stack = nil
        }
        if let stack {
            report.frames = RemoteDiagnosticStack.attributedFrames(from: stack.jsonRepresentation())
        }
        return report
    }
}

/// `app.launch`: process start until the app first becomes active. Prewarmed launches (the OS
/// starts the process before the person taps the icon) and launches into the background that
/// become active more than 60 s later are not launch waits and are not recorded.
enum AppLaunchTiming {
    @MainActor private static var observer: NSObjectProtocol?

    static func start() {
        guard ProcessInfo.processInfo.environment["ActivePrewarm"] != "1",
              let started = processStart()
        else { return }
        DispatchQueue.main.async {
            if UIApplication.shared.applicationState == .active {
                record(since: started)
                return
            }
            observer = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    if let observer { NotificationCenter.default.removeObserver(observer) }
                    observer = nil
                    record(since: started)
                }
            }
        }
    }

    /// Seconds since the process started, for other startup marks.
    static func secondsSinceProcessStart() -> Double? {
        processStart().map { Date().timeIntervalSince($0) }
    }

    private static func record(since started: Date) {
        let seconds = Date().timeIntervalSince(started)
        guard seconds >= 0, seconds <= 60 else { return }
        RemoteTelemetry.record(PerformanceOperationName.appLaunch, seconds: seconds, budgetMs: 2000)
    }

    private static let processStartDate: Date? = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1e6)
    }()

    private static func processStart() -> Date? { processStartDate }
}
