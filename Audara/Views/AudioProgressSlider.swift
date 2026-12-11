import SwiftUI

/// A custom progress slider for audio playback.
///
/// - Tracks drag position locally with @GestureState — no seek fires during drag
/// - Seeks once on finger lift, eliminating the feedback loop with the audio engine
/// - Shows a time popup above the thumb while dragging
/// - Requires minimumDistance: 4 to filter stray taps
/// - Thumb hit area is 44pt diameter to meet HIG minimum
struct AudioProgressSlider: View {
    let progress: Double                       // 0...1, live from PlayerViewModel
    let duration: Double                       // seconds, for popup label
    let formatTime: (TimeInterval) -> String
    let onSeek: (Double) -> Void               // called once on drag end with 0...1 value
    var onScrubbingChanged: ((Bool) -> Void)? = nil  // true when drag active, false on end

    var accessibilityScope: String = "Playback position"
    /// Ads marked in this episode (PinePods ad skipping), in seconds; drawn as faint marks on the track.
    var adRanges: [AdRange] = []

    @GestureState private var dragState: DragState = .inactive
    @Environment(\.colorScheme) private var colorScheme

    private enum DragState {
        case inactive
        case active(progress: Double)          // normalised 0...1

        var isActive: Bool {
            if case .active = self { return true }
            return false
        }
        var progress: Double? {
            if case .active(let p) = self { return p }
            return nil
        }
    }

    // Thumb tracks drag position during drag; real playback position otherwise
    private var displayProgress: Double {
        dragState.progress ?? progress
    }

    private var popupTimeString: String {
        let seconds = displayProgress * duration
        return formatTime(seconds)
    }

    // Visual constants
    private let trackHeight: CGFloat = 3
    private let thumbDiameter: CGFloat = 16
    private let thumbHitRadius: CGFloat = 22   // 44pt diameter hit area
    private let popupHeight: CGFloat = 28
    private let totalHeight: CGFloat = 44

    private var trackBackgroundColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.25) : Color.black.opacity(0.2)
    }

    private var trackFillColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.9) : Color.black.opacity(0.86)
    }

    private var popupTextColor: Color {
        colorScheme == .dark ? .white : .black
    }

    private var popupFillColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.12)
    }

    private var popupStrokeColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.3) : Color.black.opacity(0.2)
    }

    private var thumbColor: Color {
        colorScheme == .dark ? .white : .black
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let thumbX = displayProgress * width

            ZStack(alignment: .leading) {
                // Track background
                Capsule()
                    .fill(trackBackgroundColor)
                    .frame(height: trackHeight)
                    .frame(maxHeight: .infinity, alignment: .center)

                // Ads the player will skip (PP-2): faint marks, under the fill and the thumb.
                if duration.isFinite, duration > 0 {
                    ForEach(adRanges, id: \.self) { range in
                        let startX = min(max(range.start / duration, 0), 1) * width
                        let endX = min(max(range.end / duration, 0), 1) * width
                        Capsule()
                            .fill(MartianTheme.statusWarning.opacity(0.7))
                            .frame(width: max(2, endX - startX), height: trackHeight + 2)
                            .offset(x: startX)
                            .frame(maxHeight: .infinity, alignment: .center)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }

                // Filled portion
                Capsule()
                    .fill(trackFillColor)
                    .frame(width: max(0, thumbX), height: trackHeight)
                    .frame(maxHeight: .infinity, alignment: .center)

                // Popup label — appears above thumb during drag
                if dragState.isActive {
                    Text(popupTimeString)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundColor(popupTextColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(popupFillColor)
                                .overlay(
                                    Capsule()
                                        .stroke(popupStrokeColor, lineWidth: 0.5)
                                )
                        )
                        .fixedSize()
                        .position(
                            x: popupCentreX(thumbX: thumbX, sliderWidth: width),
                            y: totalHeight / 2 - thumbDiameter / 2 - popupHeight / 2 - 6
                        )
                        .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .bottom)))
                        .animation(.easeOut(duration: 0.12), value: dragState.isActive)
                }

                // Thumb
                Circle()
                    .fill(thumbColor)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .shadow(color: .black.opacity(0.3), radius: 4, x: 0, y: 2)
                    .scaleEffect(dragState.isActive ? 1.3 : 1.0)
                    .animation(.spring(response: 0.2, dampingFraction: 0.65), value: dragState.isActive)
                    .position(x: thumbX, y: totalHeight / 2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .local)
                    .updating($dragState) { value, state, _ in
                        let raw = value.location.x / max(width, 1)
                        state = .active(progress: min(max(raw, 0), 1))
                    }
                    .onChanged { _ in
                        onScrubbingChanged?(true)
                    }
                    .onEnded { value in
                        let raw = value.location.x / max(width, 1)
                        onSeek(min(max(raw, 0), 1))
                        onScrubbingChanged?(false)
                    }
            )
        }
        .frame(height: totalHeight)
        .onChange(of: dragState.isActive) { _, active in
            if !active { onScrubbingChanged?(false) }
        }
        // Accessibility: VoiceOver users swipe up/down to scrub
        .accessibilityElement()
        .accessibilityLabel(accessibilityScope)
        .accessibilityValue(formatTime(displayProgress * duration))
        .accessibilityHint(adRanges.isEmpty ? "" : "\(adRanges.count) \(adRanges.count == 1 ? "ad" : "ads") marked and skipped")
        .accessibilityAdjustableAction { direction in
            guard duration.isFinite, duration > 0 else { return }
            let step = 15 / duration  // Fixed media seconds, independent of book/chapter length.
            switch direction {
            case .increment: onSeek(min(1, displayProgress + step))
            case .decrement: onSeek(max(0, displayProgress - step))
            @unknown default: break
            }
        }
    }

    /// Returns the X centre of the popup, clamped so it never clips the slider edges.
    private func popupCentreX(thumbX: CGFloat, sliderWidth: CGFloat) -> CGFloat {
        let halfPopup: CGFloat = 40  // conservative estimate for popup half-width
        return min(max(thumbX, halfPopup), sliderWidth - halfPopup)
    }
}
