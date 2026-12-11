import AVFoundation
import Foundation

/// Shared audio session utilities for audiobook playback
/// Provides common setup and interruption handling logic for both iPhone and Watch
enum AudioSessionHelper {
    
    // MARK: - Audio Session Setup
    
    /// Sets up audio session optimized for audiobook/spoken content playback
    /// - Parameter allowsLongForm: Whether to use the long-form audio route policy. On watchOS this is Apple's
    ///   pattern for long audio (SDK: `AVAudioSessionRouteSharingPolicyLongFormAudio`, watchOS 5+): the category is
    ///   configured here but the session is NOT activated; callers must activate with
    ///   `activateLongFormSession()` before starting playback so the system can connect headphones / show the
    ///   route picker.
    /// - Parameter allowsAirPlay: Whether to enable AirPlay support
    /// - Returns: `.longFormPendingActivation` when the long-form policy was applied on watchOS (session not yet
    ///   active), otherwise `.activated`.
    /// - Throws: AudioSessionError if all fallback configurations fail
    @discardableResult
    static func setupAudiobookSession(allowsLongForm: Bool = false, allowsAirPlay: Bool = true) throws -> SessionSetupResult {
        let session = AVAudioSession.sharedInstance()
        
        // Primary configuration for audiobooks/spoken content
        #if os(watchOS)
        if allowsLongForm {
            do {
                try session.setCategory(
                    .playback,
                    mode: .spokenAudio,
                    policy: .longFormAudio,
                    options: []
                )
                Log.audio("Audio session configured for long-form playback on watchOS (.playback + .spokenAudio + .longFormAudio); activation deferred")
                return .longFormPendingActivation
            } catch {
                // Keep the previous configuration as a fallback so playback still works.
                Log.error("Long-form audio session setup failed on watchOS, falling back: \(error.localizedDescription)")
            }
        }
        #endif
        #if os(iOS)
        if allowsLongForm {
            do {
                try session.setCategory(
                    .playback,
                    mode: .spokenAudio,
                    policy: .longFormAudio,
                    options: []
                )
                try session.setActive(true)
                Log.audio("Audio session configured for long-form playback (.playback + .spokenAudio + .longFormAudio)")
                return .activated
            } catch {
                Log.error("Long-form audio session setup failed: \(error.localizedDescription)")
            }
        }
        #endif
        
        // Fallback 1: Standard playback with spoken audio mode
        do {
            var options: AVAudioSession.CategoryOptions = []
            
            #if os(iOS)
            if allowsAirPlay {
                options = [.allowAirPlay, .allowBluetooth, .allowBluetoothA2DP]
            }
            #else
            // On watchOS, no category options are needed for .playback
            // Bluetooth routing is handled automatically by the OS; .allowBluetooth /
            // .allowBluetoothA2DP are iOS-only hints and cause OSStatus -50 on watchOS
            options = []
            #endif
            
            try session.setCategory(
                .playback,
                mode: .spokenAudio,
                options: options
            )
            try session.setActive(true)
            #if os(iOS)
            let airplayStatus = allowsAirPlay ? " + AirPlay" : ""
            #else
            let airplayStatus = ""
            #endif
            Log.audio("Audio session activated with spoken audio (.playback + .spokenAudio\(airplayStatus))")
            return .activated
        } catch {
            Log.error("Spoken audio session setup failed: \(error.localizedDescription)")
        }
        
        // Final fallback: Basic playback category
        do {
            var options: AVAudioSession.CategoryOptions = []
            
            #if os(iOS)
            if allowsAirPlay {
                options = [.allowAirPlay]
            }
            #endif
            
            try session.setCategory(
                .playback,
                mode: .default,
                options: options
            )
            try session.setActive(true)
            Log.audio("Audio session configured with basic playback as final fallback")
            return .activated
        } catch let fallbackError {
            Log.error("All audio session configurations failed: \(fallbackError.localizedDescription)")
            throw AudioSessionError.configurationFailed(fallbackError)
        }
    }
    
    #if os(watchOS)
    /// Activates a session configured with the long-form policy (watchOS only). The system connects the
    /// output route and, when it cannot pick one automatically, presents the route picker; the call then
    /// suspends until the user chooses. Throws when no eligible route can be activated or the user
    /// cancels the picker. Must be used instead of `setActive(true)` for long-form sessions.
    static func activateLongFormSession() async throws {
        let activated = try await AVAudioSession.sharedInstance().activate(options: [])
        guard activated else { throw AudioSessionError.activationDeclined }
        Log.audio("Audio session activated (long-form)")
    }
    #endif

    /// Safely sets audio session active state
    /// - Parameter active: Whether to activate or deactivate the session
    /// - Returns: `true` if the operation succeeded, `false` if it failed
    @discardableResult
    static func setSessionActive(_ active: Bool) -> Bool {
        do {
            let options: AVAudioSession.SetActiveOptions = active ? [] : .notifyOthersOnDeactivation
            try AVAudioSession.sharedInstance().setActive(active, options: options)
            Log.audio("Audio session setActive=\(active)")
            return true
        } catch {
            Log.error("Failed to setActive=\(active): \(error.localizedDescription)")
            return false
        }
    }
    
    // MARK: - Interruption Handling
    
    /// Handles audio interruptions with configurable resume behavior
    /// - Parameters:
    ///   - notification: The interruption notification
    ///   - shouldAutoResume: Whether to automatically resume after interruption
    ///   - onInterruptionBegan: Callback when interruption begins
    ///   - onInterruptionEnded: Callback when interruption ends with resume option
    static func handleInterruption(
        _ notification: Notification,
        shouldAutoResume: Bool = true,
        onInterruptionBegan: () -> Void,
        onInterruptionEnded: (_ shouldResume: Bool) -> Void
    ) {
        guard let userInfo = notification.userInfo,
              let interruptionTypeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let interruptionType = AVAudioSession.InterruptionType(rawValue: interruptionTypeValue) else {
            return
        }
        
        switch interruptionType {
        case .began:
            Log.audio("Audio interruption began")
            onInterruptionBegan()
            
        case .ended:
            Log.audio("Audio interruption ended")
            var shouldResume = false
            
            if let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt {
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                shouldResume = options.contains(.shouldResume) && shouldAutoResume
                if shouldResume {
                    Log.audio("Auto-resuming playback after interruption")
                }
            }
            
            onInterruptionEnded(shouldResume)
            
        @unknown default:
            break
        }
    }
    
    /// Handles audio route changes
    /// - Parameters:
    ///   - notification: The route change notification  
    ///   - onDeviceDisconnected: Callback when audio device is disconnected
    static func handleRouteChange(
        _ notification: Notification,
        onDeviceDisconnected: () -> Void
    ) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }
        
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "unknown"
        
        switch reason {
        case .oldDeviceUnavailable:
            Log.audio("Audio device disconnected (\(route))")
            onDeviceDisconnected()
        case .newDeviceAvailable:
            Log.audio("New audio device connected (\(route))")
        default:
            Log.audio("Audio route changed (\(route)): \(reason.rawValue)")
        }
    }
}

// MARK: - Error Types

/// Result of `setupAudiobookSession`.
enum SessionSetupResult {
    /// The session was configured and activated.
    case activated
    /// watchOS long-form policy applied; the session is inactive until `activateLongFormSession()`.
    case longFormPendingActivation
}

enum AudioSessionError: LocalizedError {
    case configurationFailed(Error)
    case activationDeclined
    
    var errorDescription: String? {
        switch self {
        case .configurationFailed(let error):
            return "Audio session configuration failed: \(error.localizedDescription)"
        case .activationDeclined:
            return "Audio session activation was declined"
        }
    }
}