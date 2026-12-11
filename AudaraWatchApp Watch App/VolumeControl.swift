import SwiftUI
import WatchKit

/// Native Watch volume control using WKInterfaceVolumeControl.
///
/// In remote mode (playing on iPhone), uses `.companion` origin so the Digital Crown
/// controls the iPhone's system volume directly — the same mechanism Pocket Casts uses.
/// In local mode (playing on Watch), uses `.local` origin to control Watch system volume.
///
/// Apple handles all Watch↔Phone volume communication internally, eliminating the need
/// for custom WatchConnectivity volume messages, debouncing, and conflict resolution.
///
/// Focus management: `WKInterfaceVolumeControl.focus()` is an imperative WatchKit API
/// that operates outside SwiftUI's declarative focus system. A single `focus()` call in
/// `makeWKInterfaceObject` is unreliable — SwiftUI's layout pass can reset focus afterward.
/// The delayed `resignFocus()` + `focus()` pattern forces the system to re-evaluate focus
/// after SwiftUI has settled. The control is re-created (see the `.id` on its call site) whenever a
/// focus request is made, which is how focus is recovered after SwiftUI steals it.
struct VolumeControl: WKInterfaceObjectRepresentable {
    let isLocalPlayback: Bool
    let shouldOwnCrown: Bool
    let focusRequest: Int

    /// Remembers what the control was last told so `updateWKInterfaceObject` only touches focus
    /// when `shouldOwnCrown` or `focusRequest` changes. SwiftUI calls update on every parent
    /// redraw; refocusing each time churned WatchKit focus and scheduled two delayed focus calls.
    final class Coordinator {
        var shouldOwnCrown = false
        var focusRequest = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeWKInterfaceObject(context: Context) -> WKInterfaceVolumeControl {
        let origin: WKInterfaceVolumeControl.Origin = isLocalPlayback ? .local : .companion
        let control = WKInterfaceVolumeControl(origin: origin)

        context.coordinator.shouldOwnCrown = shouldOwnCrown
        context.coordinator.focusRequest = focusRequest
        if shouldOwnCrown {
            refocus(control, coordinator: context.coordinator)
        }

        return control
    }

    func updateWKInterfaceObject(_ wkInterfaceObject: WKInterfaceVolumeControl, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.shouldOwnCrown != shouldOwnCrown || coordinator.focusRequest != focusRequest else { return }
        coordinator.shouldOwnCrown = shouldOwnCrown
        coordinator.focusRequest = focusRequest

        if shouldOwnCrown {
            refocus(wkInterfaceObject, coordinator: coordinator)
        } else {
            wkInterfaceObject.resignFocus()
        }
    }

    private func refocus(_ control: WKInterfaceVolumeControl, coordinator: Coordinator) {
        // Immediate focus may not stick if SwiftUI resets focus during layout.
        control.focus()

        // Delayed resign+refocus forces focus after the visible player page settles.
        // Without this, the system can show its green Crown indicator instead of
        // routing Crown input to this control.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard coordinator.shouldOwnCrown else { return }
            control.resignFocus()
            control.focus()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard coordinator.shouldOwnCrown else { return }
            control.focus()
        }
    }
}
