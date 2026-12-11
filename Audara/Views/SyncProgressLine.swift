import SwiftUI

struct SyncProgressLine: View {
    enum StateKind: String {
        case idle, queued, transferring, awaitingconfirmation, completed, error
    }

    let progress: Double
    let state: StateKind
    let height: CGFloat
    @Environment(\.appAccent) private var appAccent

    init(progress: Double, state: String, height: CGFloat = 6) {
        self.progress = max(0.0, min(1.0, progress))
        self.state = StateKind(rawValue: state.lowercased()) ?? .idle
        self.height = height
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(backgroundColor)
                    .frame(height: height)

                Capsule()
                    .fill(foregroundGradient)
                    .frame(width: fillWidth(total: geo.size.width), height: height)
                    .animation(.easeInOut(duration: 0.25), value: progress)
            }
        }
        .frame(height: height)
    }

    private func fillWidth(total: CGFloat) -> CGFloat {
        switch state {
        case .completed:
            return total
        case .awaitingconfirmation:
            return total  // Show full bar when awaiting confirmation
        case .queued, .idle:
            return total * 0.08 // Subtle indication
        case .transferring:
            return total * progress
        case .error:
            return total * 0.12 // Small red indicator for errors
        }
    }

    private var backgroundColor: Color {
        switch state {
        case .error:
            return MartianTheme.statusError.opacity(0.2)
        case .completed:
            return MartianTheme.statusSuccess.opacity(0.2)
        case .queued:
            return MartianTheme.statusWarning.opacity(0.2)
        case .transferring, .awaitingconfirmation:
            return appAccent.opacity(0.2)
        default:
            return MartianTheme.statusMuted.opacity(0.2)
        }
    }

    private var foregroundGradient: LinearGradient {
        switch state {
        case .error:
            return LinearGradient(
                colors: [MartianTheme.statusError.opacity(0.7), MartianTheme.statusError],
                startPoint: .leading,
                endPoint: .trailing
            )
        case .completed:
            return LinearGradient(
                colors: [MartianTheme.statusSuccess.opacity(0.8), MartianTheme.statusSuccess],
                startPoint: .leading,
                endPoint: .trailing
            )
        case .queued:
            return LinearGradient(
                colors: [MartianTheme.statusWarning.opacity(0.7), MartianTheme.statusWarning],
                startPoint: .leading,
                endPoint: .trailing
            )
        case .transferring:
            return LinearGradient(
                colors: [appAccent.opacity(0.6), appAccent],
                startPoint: .leading,
                endPoint: .trailing
            )
        case .awaitingconfirmation:
            return LinearGradient(
                colors: [appAccent.opacity(0.5), appAccent.opacity(0.7)],
                startPoint: .leading,
                endPoint: .trailing
            )
        case .idle:
            return LinearGradient(
                colors: [MartianTheme.statusMuted.opacity(0.4), MartianTheme.statusMuted.opacity(0.6)],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }
}
