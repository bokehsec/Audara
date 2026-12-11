import SwiftUI

private struct AppAccentColorKey: EnvironmentKey {
    static let defaultValue: Color = AccentColorOption.default.color
}

extension EnvironmentValues {
    var appAccent: Color {
        get { self[AppAccentColorKey.self] }
        set { self[AppAccentColorKey.self] = newValue }
    }
}
