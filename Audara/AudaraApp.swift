import SwiftUI
import WatchConnectivity
import OSLog
import CoreData

@MainActor
final class StartupResponsivenessTracker {
    static let shared = StartupResponsivenessTracker()

    private let launchStart = CFAbsoluteTimeGetCurrent()
    private var firstFrameLogged = false
    private var firstInteractionLogged = false
    private let logger = Logger(subsystem: "com.audara.app", category: "startup")

    private init() {}

    func markAppInit() {
        logger.info("startup.app_init")
    }

    func markFirstFrameRendered() {
        guard !firstFrameLogged else { return }
        firstFrameLogged = true
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - launchStart) * 1000
        logger.info("startup.first_frame_ms=\(String(format: "%.1f", elapsedMs), privacy: .public)")
        // Remote telemetry measures from process start (includes pre-main work the person waits through).
        RemoteTelemetry.record(
            PerformanceOperationName.appFirstFrame,
            seconds: AppLaunchTiming.secondsSinceProcessStart() ?? elapsedMs / 1000,
            budgetMs: 1500
        )
    }

    func markFirstInteractionAccepted(source: String) {
        guard !firstInteractionLogged else { return }
        firstInteractionLogged = true
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - launchStart) * 1000
        logger.info("startup.first_interaction_ms=\(String(format: "%.1f", elapsedMs), privacy: .public) source=\(source, privacy: .public)")
    }
}

/// Facts about how this process was launched.
enum AppRuntime {
    /// True when the app is only the host process for the XCTest unit-test bundle.
    ///
    /// The unit tests run inside the real app, so the app's own launch work (the main
    /// screen, feed refresh, download resume, Watch sync, remote log upload) would read
    /// and change whatever library the simulator holds and compete with the tests.
    /// Xcode sets these variables only for the test-host launch; they are never present
    /// in a normal or TestFlight launch, so this is false outside tests.
    static let isUnitTestHost: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
    }()
}

@main
struct AudaraApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var persistenceController = PersistenceController.shared
    @State private var didDismissRecoveryAlert = false

    let watchConnectivityManager = WatchConnectivityManager.shared
    let watchSyncCoordinator = WatchSyncCoordinator.shared
    let downloadManager = PodcastDownloadManager.shared
    let deferredStartup = DeferredStartupCoordinator.shared
    @AppStorage(AppPreferenceKey.preferredTheme) private var preferredThemeRaw: String = AppTheme.dark.rawValue
    @AppStorage(AppPreferenceKey.accentColor) private var accentColorRaw: String = AccentColorOption.default.rawValue

    private let logger = Logger(subsystem: "com.audara.app", category: "app")

    init() {
        logger.info("📱 🚀 AudaraApp init - ENHANCED DIAGNOSTICS VERSION")
        StartupResponsivenessTracker.shared.markAppInit()
        AppLaunchTiming.start()
        
        // Setup error monitoring and logging
        setupErrorMonitoring()
        
        logger.info("📱 ✅ This confirms our enhanced logging is working!")
        logger.info("📱 ✅ Error monitoring configured")
        
        // Services are initialized as singletons
    }
    
    private func setupErrorMonitoring() {
        // Monitor common system errors (non-critical Launch Services errors are expected)
        logger.info("📱 ℹ️ Note: Launch Services database errors (-54) are common system warnings and typically non-critical")
        logger.info("📱 ℹ️ These occur especially in simulator environments and usually don't affect app functionality")
        logger.info("📱 ℹ️ RBS assertion errors are also common system-level warnings in development")
        logger.info("📱 ℹ️ Core Animation (CA) event reporting failures are also non-critical system warnings")
        
        // Log system info for debugging
        #if targetEnvironment(simulator)
        logger.info("📱 🔧 Running in iOS Simulator - some system services may show warnings")
        #else
        logger.info("📱 📱 Running on physical device")
        #endif
        
        logger.info("Error monitoring and system diagnostics configured")
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if AppRuntime.isUnitTestHost {
                    // Unit-test host: no main screen, so no view model starts loading or
                    // refreshing the simulator's library while the tests run.
                    Color.clear
                } else if let failureMessage = persistenceController.startupState.failureMessage {
                    StartupFailureView(message: failureMessage) {
                        persistenceController.retryStartup()
                    }
                } else {
                    MainTabView(viewContext: persistenceController.container.viewContext)
                        .environment(\.managedObjectContext, persistenceController.container.viewContext)
                        .preferredColorScheme(preferredTheme.preferredColorScheme)
                        .tint(resolvedAccent)
                        .environment(\.appAccent, resolvedAccent)
                }
            }
            .alert(
                "Audiobooks Reset",
                isPresented: Binding(
                    get: {
                        persistenceController.startupState.recoveryMessage != nil && !didDismissRecoveryAlert
                    },
                    set: { newValue in
                        if !newValue {
                            didDismissRecoveryAlert = true
                        }
                    }
                )
            ) {
                Button("OK") {
                    didDismissRecoveryAlert = true
                }
            } message: {
                Text(persistenceController.startupState.recoveryMessage ?? "")
            }
            .onOpenURL { url in
                handleOpenURL(url)
            }
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            handleScenePhaseChange(oldPhase: oldPhase, newPhase: newPhase)
            // Send queued Storyteller progress when the app comes forward (and promptly when
            // it leaves, while iOS still grants execution time).
            if StorytellerAccountStore.shared.isConnected {
                if newPhase == .background {
                    StorytellerProgressBridge.shared.deliverWithBackgroundTime()
                } else if newPhase == .active {
                    StorytellerProgressBridge.shared.scheduleDelivery(after: 1)
                }
            }
            // PinePods: send pending play-state changes on the way out, reconcile on the way in.
            if PinePodsAccountStore.shared.isConnected {
                if newPhase == .background {
                    PinePodsSyncBridge.shared.deliverWithBackgroundTime()
                } else if newPhase == .active {
                    PinePodsSyncBridge.shared.foregroundSync()
                }
            }
        }
        .onChange(of: accentColorRaw) { _, _ in
            WatchConnectivityManager.shared.pushWatchPreferencesToWatch()
        }
    }

    private func handleOpenURL(_ url: URL) {
        guard url.scheme == "audara" else { return }
        NotificationCenter.default.post(name: .audaraOpenURL, object: url)
    }

    private var preferredTheme: AppTheme {
        AppTheme(rawValue: preferredThemeRaw) ?? .dark
    }

    private var resolvedAccent: Color {
        AccentColorOption(rawValue: accentColorRaw)?.color ?? AccentColorOption.default.color
    }

    private func handleScenePhaseChange(oldPhase: ScenePhase, newPhase: ScenePhase) {
        logger.info("📱 Scene phase: \(String(describing: oldPhase)) → \(String(describing: newPhase))")

        guard persistenceController.startupState.failureMessage == nil,
              !AppRuntime.isUnitTestHost else {
            return
        }

        if newPhase == .background {
            PerformanceClock.backgrounded()
            WatchSyncCoordinator.shared.handleAppDidBackground()
            AppDelegate.flushWatchSyncOnSceneBackground()
            AppDelegate.scheduleNextFeedRefresh()
            AppDelegate.scheduleNextWatchSyncPump()
            AppDelegate.scheduleNextICloudBackup()
            // BGTask delivery is opportunistic and may never fire, so also take
            // the chance to back up here when a day has elapsed. The shared
            // due-check keeps the two paths from double-running.
            Task { await AppDelegate.runICloudBackupIfDue(reason: "scene-background") }
            // Don't hold a timer while suspended; polling resumes on foreground.
            WatchDiagnosticLogPoller.shared.stop()
            RemoteLogs.handleAppDidBackground()
        }

        // Only trigger on first transition to active
        if newPhase == .active && oldPhase != .active {
            RemoteLogs.handleAppDidBecomeActive()
            if oldPhase == .background {
                NotificationCenter.default.post(name: .appDidResumeActive, object: nil)

                // Repeatable prefetch: re-runs Continue Listening + On Deck prefetch
                // if enough time has passed since the last run (15-min staleness guard).
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    await MainActor.run {
                        PodcastDownloadManager.shared.runRepeatablePrefetch(reason: "background-resume")
                        WatchSyncCoordinator.shared.requestTransferPump(reason: "foregroundResume")
                        WatchSyncCoordinator.shared.reconcileOnForegroundResume()
                    }
                    _ = await StorageService.shared.performPodcastStorageMaintenance(
                        container: PersistenceController.shared.container,
                        allowOrphanScan: true
                    )
                }
            }
            Task {
                // Small settle delay to ensure UI is fully ready
                try? await Task.sleep(for: .milliseconds(500))
                await deferredStartup.performDeferredStartup()
                // Started after deferred startup so log polling never competes with
                // launch work. No-ops unless diagnostic capture is enabled.
                WatchDiagnosticLogPoller.shared.start()
            }
        }
    }
}

private struct StartupFailureView: View {
    let message: String
    var onRetry: () -> Void

    var body: some View {
        ZStack {
            MartianTheme.backgroundGradient
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                Text("Startup Failed")
                    .font(MartianTheme.Typography.pageTitle)
                    .foregroundColor(MartianTheme.textPrimary)
                    .minimumScaleFactor(0.8)

                Text("Audara could not open its local library database.")
                    .foregroundColor(MartianTheme.textPrimary)

                Text(message)
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)
                    .textSelection(.enabled)

                Text("Try again after checking available storage and file permissions.")
                    .font(MartianTheme.Typography.rowMeta)
                    .foregroundColor(MartianTheme.textSecondary)

                HStack(spacing: 12) {
                    Button {
                        onRetry()
                    } label: {
                        Text("Try Again")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MartianTheme.accent)

                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Text("Open Settings")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(MartianTheme.accent)
                }
                .padding(.top, 8)
            }
            .padding(24)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(MartianTheme.Fill.overlay)
            )
            .padding(.horizontal, 24)
        }
    }
}
