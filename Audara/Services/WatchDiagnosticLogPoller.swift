import Foundation
import WatchConnectivity

/// Periodically pulls the Watch's diagnostic log onto the iPhone so both logs are
/// available for export without having to reach for the Watch.
///
/// This is strictly best-effort and must never interfere with app functionality:
/// - Polls only while diagnostic capture is enabled.
/// - Skips silently when the Watch is not reachable — no retry storms, no user-facing errors.
/// - Never blocks the main thread; the reply is handed straight to the log store's
///   background queue for writing.
/// - Only one request is ever in flight at a time.
@MainActor
final class WatchDiagnosticLogPoller {
    static let shared = WatchDiagnosticLogPoller()

    /// How often to pull the Watch log while capture is enabled and the Watch is reachable.
    private let pollInterval: TimeInterval = 5 * 60
    /// Floor between any two requests, so event-driven pulls (reachability changes,
    /// diagnostics screen appearing) can't stack up into a burst.
    private let minimumRequestSpacing: TimeInterval = 30
    /// A snapshot that never replies must not wedge the poller forever.
    private let requestTimeout: TimeInterval = 20

    private var timer: Timer?
    private var isRequestInFlight = false
    private var lastRequestStartedAt: Date?
    private var requestGeneration: UInt64 = 0

    private(set) var lastSuccessAt: Date?
    private(set) var lastFailureReason: String?

    private init() {}

    // MARK: - Lifecycle

    /// Begin periodic polling. Safe to call repeatedly; extra calls are ignored.
    func start() {
        guard timer == nil else { return }

        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollIfPossible(trigger: "timer")
            }
        }
        // Tolerance lets the system coalesce this with other wake-ups rather than
        // forcing a dedicated one — this is background housekeeping, not time-critical.
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        pollIfPossible(trigger: "start")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Called when the Watch becomes reachable — the best moment to grab a fresh snapshot.
    func handleWatchDidBecomeReachable() {
        pollIfPossible(trigger: "reachable")
    }

    /// Called when the diagnostics screen appears, so the displayed state is current.
    func handleDiagnosticsScreenAppeared() {
        pollIfPossible(trigger: "diagnostics-open")
    }

    // MARK: - Polling

    /// Attempt a poll, bailing out quietly if now isn't a good time.
    private func pollIfPossible(trigger: String) {
        guard DiagnosticLogStore.shared.isCaptureEnabled else { return }
        guard isRequestInFlight == false else { return }

        if let lastRequestStartedAt,
           Date().timeIntervalSince(lastRequestStartedAt) < minimumRequestSpacing {
            return
        }

        guard let session = WatchConnectivityManager.shared.session,
              session.activationState == .activated,
              session.isReachable else {
            // Watch is asleep, out of range, or the app isn't running. Expected and harmless.
            return
        }

        requestSnapshot(session: session, trigger: trigger)
    }

    /// Fetch a snapshot on demand (the diagnostics screen's manual button).
    /// - Parameter completion: Called on the main actor with a short status message.
    func requestSnapshotNow(completion: @escaping (String) -> Void) {
        guard isRequestInFlight == false else {
            completion("Already fetching a Watch snapshot")
            return
        }

        guard let session = WatchConnectivityManager.shared.session,
              session.activationState == .activated,
              session.isReachable else {
            completion("Watch must be reachable to fetch a snapshot")
            return
        }

        requestSnapshot(session: session, trigger: "manual", completion: completion)
    }

    private func requestSnapshot(
        session: WCSession,
        trigger: String,
        completion: ((String) -> Void)? = nil
    ) {
        isRequestInFlight = true
        lastRequestStartedAt = Date()

        // Each request gets a generation so a late reply (or a fired timeout) can only
        // resolve the request it belongs to.
        requestGeneration &+= 1
        let generation = requestGeneration

        // Guards against a reply handler that never fires leaving the poller wedged.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(self?.requestTimeout ?? 20))
            self?.resolve(
                generation: generation,
                successMessage: nil,
                failureReason: "Watch log request timed out",
                completion: completion
            )
        }

        let message: [String: Any] = [
            "action": "requestDiagnosticLogSnapshot",
            "maxBytes": WatchDiagnosticLogSnapshot.defaultMaxBytes,
            "trigger": trigger,
            "timestamp": Date().timeIntervalSince1970
        ]

        session.sendMessage(message, replyHandler: { reply in
            // Hand the payload to the log store's background queue immediately; the
            // main actor only records the outcome.
            let logText = (reply["logText"] as? String) ?? ""
            let deviceName = (reply["device"] as? String) ?? "watch"
            let captureEnabled = (reply["captureEnabled"] as? Bool) ?? true

            if logText.isEmpty == false {
                DiagnosticLogStore.shared.storeCompanionSnapshot(deviceName: deviceName, text: logText)
                RemoteLogs.relayWatchSnapshot(logText, reply: reply)
            }

            Task { @MainActor [weak self] in
                if logText.isEmpty {
                    self?.resolve(
                        generation: generation,
                        successMessage: nil,
                        failureReason: captureEnabled ? "Watch log is empty" : "Watch diagnostic capture is off",
                        completion: completion
                    )
                } else {
                    self?.resolve(
                        generation: generation,
                        successMessage: "Fetched Watch log",
                        failureReason: nil,
                        completion: completion
                    )
                }
            }
        }, errorHandler: { error in
            Task { @MainActor [weak self] in
                self?.resolve(
                    generation: generation,
                    successMessage: nil,
                    failureReason: "Failed to fetch Watch log: \(error.localizedDescription)",
                    completion: completion
                )
            }
        })
    }

    /// Complete a request exactly once. Late replies and expired timeouts carrying a
    /// stale generation are ignored.
    private func resolve(
        generation: UInt64,
        successMessage: String?,
        failureReason: String?,
        completion: ((String) -> Void)?
    ) {
        guard generation == requestGeneration, isRequestInFlight else { return }
        isRequestInFlight = false

        if let failureReason {
            lastFailureReason = failureReason
            completion?(failureReason)
        } else {
            lastSuccessAt = Date()
            lastFailureReason = nil
            completion?(successMessage ?? "Fetched Watch log")
        }
    }
}
