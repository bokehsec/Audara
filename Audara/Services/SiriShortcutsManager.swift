import Intents
import Foundation

class SiriShortcutsManager: NSObject, ObservableObject {
    static let shared = SiriShortcutsManager()

    func donateShortcuts() {
        // Create a simple play media intent
        let intent = INPlayMediaIntent()
        
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.donate { error in
            if let error = error {
                #if DEBUG
                print("Failed to donate shortcut: \(error.localizedDescription)")
                #endif
            } else {
                #if DEBUG
                print("Successfully donated Siri shortcut")
                #endif
            }
        }
    }

    func handleIntent(_ intent: INIntent) -> INIntentResponse {
        if intent is INPlayMediaIntent {
            Task { @MainActor in
                AudioManager.shared.play()
            }
            return INPlayMediaIntentResponse(code: .success, userActivity: nil)
        }

        // For unsupported intents, return a failure response
        return INPlayMediaIntentResponse(code: .failure, userActivity: nil)
    }
}
