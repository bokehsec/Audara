import AVFoundation
import Foundation

/// Shared audio session utilities for audiobook playback
/// Provides common setup and interruption handling logic for both iPhone and Watch
enum AudioSessionHelper {
    
    // MARK: - Audio Session Setup
    
    /// Sets up audio session optimized for audiobook/spoken content playback
    /// - Parameter allowsLongForm: Whether to use long-form audio policy (iPhone only, not supported on Watch)
    /// - Parameter allowsAirPlay: Whether to enable AirPlay support
    /// - Throws: AudioSessionError if all fallback configurations fail
    static func setupAudiobookSession(allowsLongForm: Bool = false, allowsAirPlay: Bool = true) throws {
        let session = AVAudioSession.sharedInstance()
        func logSessionError(_ prefix: String, error: Error) {
            let nsError = error as NSError
            #if DEBUG
            print("\(prefix): \(nsError.localizedDescription) (domain: \(nsError.domain), code: \(nsError.code))")
            #endif
        }
        
        #if DEBUG
        print("🎧 Audio session setup starting (longForm=\(allowsLongForm), airPlay=\(allowsAirPlay))")
        #endif
        
        // Primary configuration for audiobooks/spoken content
        // Note: .longFormAudio policy is only available on iOS
        #if os(iOS)
        if allowsLongForm {
            do {
                // Long-form audio policy doesn't support mixing options (including .allowAirPlay)
                // This is exclusive playback mode for audiobooks/podcasts
                let options: AVAudioSession.CategoryOptions = []
                try session.setCategory(
                    .playback,
                    mode: .spokenAudio,
                    policy: .longFormAudio,
                    options: options
                )
                try session.setActive(true)
                #if DEBUG
                print("✅ Audio session configured for long-form playback (.playback + .spokenAudio + .longFormAudio)")
                #endif
                return
            } catch {
                logSessionError("⚠️ Long-form audio session setup failed", error: error)
                // Deactivate session to clear bad state before trying fallback configurations
                try? session.setActive(false)
            }
        }
        #endif
        
        // Fallback 1: Standard playback with spoken audio mode
        do {
            var options: AVAudioSession.CategoryOptions = []
            if allowsAirPlay {
                options.insert(.allowAirPlay)
                options.insert(.allowBluetoothA2DP)
            }
            
            try session.setCategory(
                .playback,
                mode: .spokenAudio,
                options: options
            )
            try session.setActive(true)
            let airplayStatus = allowsAirPlay ? " + AirPlay" : ""
            #if DEBUG
            print("✅ Audio session activated with spoken audio (.playback + .spokenAudio\(airplayStatus))")
            #endif
            return
        } catch {
            logSessionError("⚠️ Spoken audio session setup failed", error: error)
            // Deactivate session to clear bad state before trying final fallback
            try? session.setActive(false)
        }
        
        // Final fallback: Basic playback category
        do {
            let options: AVAudioSession.CategoryOptions = allowsAirPlay ? [.allowAirPlay] : []
            
            try session.setCategory(
                .playback,
                mode: .default,
                options: options
            )
            try session.setActive(true)
            #if DEBUG
            print("✅ Audio session configured with basic playback as final fallback")
            #endif
        } catch let fallbackError {
            logSessionError("❌ All audio session configurations failed", error: fallbackError)
            throw AudioSessionError.configurationFailed(fallbackError)
        }
    }
    
    /// Safely sets audio session active state
    /// - Parameter active: Whether to activate or deactivate the session
    static func setSessionActive(_ active: Bool) {
        do {
            let options: AVAudioSession.SetActiveOptions = active ? [] : .notifyOthersOnDeactivation
            try AVAudioSession.sharedInstance().setActive(active, options: options)
            #if DEBUG
            print("✅ Audio session setActive=\(active)")
            #endif
        } catch {
            let nsError = error as NSError
            #if DEBUG
            print("❌ Failed to setActive=\(active): \(nsError.localizedDescription) (domain: \(nsError.domain), code: \(nsError.code))")
            #endif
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
            #if DEBUG
            print("🔇 Audio interruption began")
            #endif
            onInterruptionBegan()
            
        case .ended:
            #if DEBUG
            print("🔊 Audio interruption ended")
            #endif
            var shouldResume = false
            
            if let optionsValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt {
                let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                shouldResume = options.contains(.shouldResume) && shouldAutoResume
                if shouldResume {
                    #if DEBUG
                    print("▶️ Auto-resuming playback after interruption")
                    #endif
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
            #if DEBUG
            print("🎧 Audio device disconnected (\(route))")
            #endif
            onDeviceDisconnected()
        case .newDeviceAvailable:
            #if DEBUG
            print("🎧 New audio device connected (\(route))")
            #endif
        default:
            #if DEBUG
            print("🔄 Audio route changed (\(route)): \(reason.rawValue)")
            #endif
        }
    }
}

// MARK: - Error Types

enum AudioSessionError: LocalizedError {
    case configurationFailed(Error)
    
    var errorDescription: String? {
        switch self {
        case .configurationFailed(let error):
            return "Audio session configuration failed: \(error.localizedDescription)"
        }
    }
}
