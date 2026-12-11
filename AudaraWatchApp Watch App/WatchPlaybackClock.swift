import Foundation

/// Per-tick playback display values, kept out of `WatchViewModel` so a 1–4 Hz clock tick
/// redraws only the views that show elapsed time or the progress bar, not every screen
/// observing the view model. Views that read `progress` / `formattedTime` must observe this
/// object; `WatchViewModel.progress` and `.formattedTime` forward here without publishing.
@MainActor
final class WatchPlaybackClock: ObservableObject {
    @Published private(set) var progress: Double = 0
    @Published private(set) var formattedTime = "0:00"

    /// Publishes only when a value actually changes (`formattedTime` changes once a second).
    func update(progress: Double? = nil, formattedTime: String? = nil) {
        if let progress, progress != self.progress { self.progress = progress }
        if let formattedTime, formattedTime != self.formattedTime { self.formattedTime = formattedTime }
    }
}
