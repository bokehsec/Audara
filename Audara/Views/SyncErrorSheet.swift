import SwiftUI

struct SyncErrorSheet: View {
    let errorMessage: String?
    let errorCode: Int
    let isRetryable: Bool
    let onRetry: () -> Void
    let onStopSync: (() -> Void)?
    let onDismiss: () -> Void

    init(
        errorMessage: String?,
        errorCode: Int,
        isRetryable: Bool,
        onRetry: @escaping () -> Void,
        onStopSync: (() -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.errorMessage = errorMessage
        self.errorCode = errorCode
        self.isRetryable = isRetryable
        self.onRetry = onRetry
        self.onStopSync = onStopSync
        self.onDismiss = onDismiss
    }

    private var displayMessage: String {
        if let msg = errorMessage, !msg.isEmpty {
            return msg
        }
        return "An unknown sync error occurred."
    }

    @Environment(\.appAccent) private var appAccent
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundColor(.red)

                    Text("Watch Sync Failed")
                        .font(.headline)

                    Spacer()
                }

                Text(displayMessage)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                VStack(spacing: 12) {
                    if isRetryable {
                        Button("Retry") {
                            onRetry()
                        }
                        .font(.body.weight(.semibold))
                        .frame(minHeight: 44)
                        .buttonStyle(.martianPrimary)
                        .tint(appAccent)
                    }

                    if let onStopSync {
                        Button("Stop Syncing", role: .destructive) {
                            onStopSync()
                        }
                        .font(.body.weight(.semibold))
                        .frame(minHeight: 44)
                    }

                    Button(isRetryable ? "Dismiss" : "OK") {
                        onDismiss()
                    }
                    .font(.body)
                    .frame(minHeight: 44)
                    .foregroundColor(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(MartianTheme.background)
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
