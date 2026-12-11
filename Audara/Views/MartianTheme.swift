import SwiftUI
import UIKit
import CoreImage

// MARK: - Screen-Class Environment Key

private struct MiniPlayerClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat = MartianTheme.Layout.miniPlayerClearance
}

private struct ScreenClassKey: EnvironmentKey {
    static let defaultValue = MartianTheme.ScreenClass.standard
}

extension EnvironmentValues {
    var miniPlayerClearance: CGFloat {
        get { self[MiniPlayerClearanceKey.self] }
        set { self[MiniPlayerClearanceKey.self] = newValue }
    }

    var screenClass: MartianTheme.ScreenClass {
        get { self[ScreenClassKey.self] }
        set { self[ScreenClassKey.self] = newValue }
    }
}

enum MartianTheme {
    enum ScreenClass: Sendable {
        case compact
        case standard
        case large

        static func forWidth(_ width: CGFloat) -> ScreenClass {
            if width <= 375 { return .compact }
            if width >= 414 { return .large }
            return .standard
        }
    }
    // MARK: - Native clarity adaptive colors

    static let background = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 16 / 255, green: 16 / 255, blue: 18 / 255, alpha: 1)
            : .systemGroupedBackground
    })

    static let surface = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 28 / 255, green: 28 / 255, blue: 30 / 255, alpha: 1)
            : .systemBackground
    })

    @available(*, deprecated, message: "Use @Environment(\\.appAccent)")
    static let accent = AccentColorOption.default.color

    static let textPrimary = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark ? .white : .label
    })

    static let textSecondary = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 161 / 255, green: 161 / 255, blue: 170 / 255, alpha: 1)
            : .secondaryLabel
    })

    static let separator = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 132 / 255, green: 132 / 255, blue: 136 / 255, alpha: 0.18)
            : UIColor(red: 60 / 255, green: 60 / 255, blue: 67 / 255, alpha: 0.08)
    })

    static let gradientTop = background
    @available(*, deprecated, message: "Use @Environment(\\.appAccent)")
    static let statusInfo = accent
    static let statusSuccess = Color.green
    static let statusWarning = Color.orange
    static let statusError = Color.red
    static let statusMuted = textSecondary

    static var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: [background, background],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    enum Fill {
        static let card = surface
        static let picker = Color(UIColor.tertiarySystemFill)
        static let overlay = surface
        static let miniPlayer = surface
        static let heroCard = surface
        static let tray = surface
        static let chrome = surface

    }

    /// Black or white, whichever reads better on a filled accent-coloured button.
    static func readableForeground(on accent: Color, colorScheme: ColorScheme) -> Color {
        let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
        let color = UIColor(accent).resolvedColor(with: traits)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return .white }
        func linear(_ value: CGFloat) -> Double {
            let value = Double(value)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        return luminance > 0.179 ? .black : .white
    }

    enum Layout {
        /// Keeps browsing, reading and the playback dock within easy visual reach on wide windows.
        static let readableContentWidth: CGFloat = 820
        static let sectionGap: CGFloat = 24
        static let sectionInnerGap: CGFloat = 12
        static let compactSectionInnerGap: CGFloat = 6
        static let listCardGap: CGFloat = 3
        static let containerHorizontal: CGFloat = 16
        static let contentHorizontal: CGFloat = 16      // text/trailing padding
        static let rowContentPadding: CGFloat = 12
        static let listRowContentPadding: CGFloat = 8
        static let compactRowContentPadding: CGFloat = listRowContentPadding
        /// Opacity applied to a whole content row when its item has been played/completed.
        /// Recedes finished content uniformly (artwork + text + metadata) without hiding it.
        static let playedRowOpacity: Double = 0.55
        static let rowCornerRadius: CGFloat = 12
        static let carouselGap: CGFloat = 12
        static let carouselCardWidth: CGFloat = 120
        static let listRowArtworkSize: CGFloat = 70  // fixed square, vertically centered — all list rows
        static let listRowArtworkPadding: CGFloat = 6  // inset artwork from row edges on all sides
        static let listRowArtworkCornerRadius: CGFloat = 0  // square — flat separator style
        static let carouselCardArtworkSize: CGFloat = 108
        static let listRowHStackSpacing: CGFloat = 12
        static let listRowTextVStackSpacing: CGFloat = 4
        // One list-row spec (Home, Podcasts, episodes, playlists, audiobooks, Discover lists).
        // Row artwork/text start at `contentHorizontal(for:)`, the same margin as section headers
        // and the page title; rows use zero list-row insets plus `martianRowSurface()`.
        static let rowArtworkSize: CGFloat = 56
        static let rowArtworkCornerRadius: CGFloat = 8
        static let rowContentSpacing: CGFloat = 12
        static let rowVerticalPadding: CGFloat = listRowContentPadding

        /// Where a row's text starts, measured from the screen edge: the separator begins here.
        static func rowTextLeading(for sc: ScreenClass, artworkSize: CGFloat = rowArtworkSize) -> CGFloat {
            contentHorizontal(for: sc) + artworkSize + rowContentSpacing
        }

        /// Pixels needed for artwork shown at `points` (rounded up to 32 px buckets so rows share cache entries).
        static func artworkPixelSize(points: CGFloat, scale: CGFloat) -> Int {
            Int((points * max(scale, 1) / 32).rounded(.up)) * 32
        }

        static let listRowInsetVertical: CGFloat = 0    // separator line provides row division
        static let listRowInsetHorizontal: CGFloat = 16
        static let regularRowInsetVertical: CGFloat = listRowInsetVertical
        static let regularRowInsetHorizontal: CGFloat = listRowInsetHorizontal
        static let sortContainerVerticalPadding: CGFloat = 6
        static let topInset: CGFloat = 8
        static let miniPlayerClearance: CGFloat = 100
        static let bottomChromeFadeHeight: CGFloat = 112
        static let bottomChromeFadeExtension: CGFloat = 72
        static let playerHeroCornerRadius: CGFloat = 24
        static let playerChromeCornerRadius: CGFloat = 18
        static let playerMiniCornerRadius: CGFloat = 20

        // MARK: - Per-class lookups

        static func containerHorizontal(for sc: ScreenClass) -> CGFloat {
            switch sc {
            case .compact: return 14
            case .standard: return 16
            case .large: return 18
            }
        }

        static func contentHorizontal(for sc: ScreenClass) -> CGFloat {
            switch sc {
            case .compact: return 14
            case .standard: return 16
            case .large: return 18
            }
        }

        static func sectionGap(for sc: ScreenClass) -> CGFloat {
            switch sc {
            case .compact: return 20
            case .standard: return 24
            case .large: return 28
            }
        }

        static func sectionInnerGap(for sc: ScreenClass) -> CGFloat {
            switch sc {
            case .compact: return 10
            case .standard: return 12
            case .large: return 14
            }
        }

        static func listRowArtworkSize(for sc: ScreenClass) -> CGFloat {
            switch sc {
            case .compact: return 60
            case .standard: return 70
            case .large: return 74
            }
        }

        static func topInset(for sc: ScreenClass) -> CGFloat {
            switch sc {
            case .compact: return 6
            case .standard: return 8
            case .large: return 10
            }
        }
    }

    enum Typography {
        static let pageTitle: Font = .largeTitle.bold()
        static let sectionTitle: Font = .title3.bold()
        static let mediaPrimaryTitle: Font = .body // 17pt
        static let mediaSecondaryIdentity: Font = .callout
        static let mediaMeta: Font = .footnote
        static let rowTitle: Font = mediaPrimaryTitle
        static let rowDescription: Font = .footnote               // 13pt
        static let rowSubtitle: Font = .footnote
        static let rowMeta: Font = mediaMeta
        /// The one list-row title and metadata style (see `Layout.rowArtworkSize`).
        static let listRowTitle: Font = .body.weight(.semibold)
        static let listRowMeta: Font = .subheadline
        static let chip: Font = .caption.weight(.medium)
        static let ctaSmall: Font = .caption2.weight(.semibold)
        static let badgeStrong: Font = .caption2.weight(.bold)
    }

    // Backward-compatible aliases while callsites migrate to Layout tokens.
    enum Spacing {
        static let sectionGap: CGFloat = Layout.sectionGap
        static let innerGap: CGFloat = Layout.sectionInnerGap
        static let contentHorizontal: CGFloat = Layout.contentHorizontal
        static let containerHorizontal: CGFloat = Layout.containerHorizontal
        static let listRowVertical: CGFloat = Layout.regularRowInsetVertical
        static let listRowHorizontal: CGFloat = Layout.regularRowInsetHorizontal
        static let topInset: CGFloat = Layout.topInset
        static let miniPlayerClearance: CGFloat = Layout.miniPlayerClearance
    }

    /// Clip shape for flush artwork in list rows — square corners for flat separator style.
    static var flushArtworkClipShape: some Shape { Rectangle() }

    static func statusColor(for status: SyncStatusColor) -> Color {
        switch status {
        case .blue:
            return statusInfo
        case .green:
            return statusSuccess
        case .orange:
            return statusWarning
        case .red:
            return statusError
        case .secondary:
            return statusMuted
        }
    }

    static func statusColor(for state: String) -> Color {
        switch state.lowercased() {
        case "queued":
            return statusWarning
        case "transferring", "awaitingconfirmation":
            return statusInfo
        case "completed":
            return statusSuccess
        case "error":
            return statusError
        default:
            return statusMuted
        }
    }

    static func dynamicGradientTop(accent: Color) -> Color {
        let uiColor = UIColor(accent)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        uiColor.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(hue: h, saturation: s * 0.8, brightness: b * 0.35, alpha: 1.0)
                : UIColor(hue: h, saturation: s * 0.4, brightness: min(b * 1.6, 1.0), alpha: 1.0)
        })
    }

    @ViewBuilder
    static func accentBloom(
        color: Color,
        colorScheme: ColorScheme,
        diameter: CGFloat = 420,
        centerY: CGFloat? = nil
    ) -> some View {
        let maxOpacity = colorScheme == .dark ? 0.50 : 0.25

        GeometryReader { geometry in
            Circle()
                .fill(
                    RadialGradient(
                        stops: [
                            .init(color: color.opacity(maxOpacity), location: 0.0),
                            .init(color: color.opacity(maxOpacity * 0.7), location: 0.28),
                            .init(color: color.opacity(maxOpacity * 0.28), location: 0.6),
                            .init(color: Color.clear, location: 1.0)
                        ],
                        center: .center,
                        startRadius: 8,
                        endRadius: diameter * 0.5
                    )
                )
                .frame(width: diameter, height: diameter)
                .blur(radius: colorScheme == .dark ? 20 : 22)
                .blendMode(colorScheme == .dark ? .screen : .normal)
                .position(
                    x: geometry.size.width / 2,
                    y: centerY ?? (geometry.size.height * 0.34)
                )
            }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    @ViewBuilder
    static func blurredArtworkBackground(image: UIImage?, emphasis: Double = 1.0, colorScheme: ColorScheme = .dark, accent: Color = Color(red: 1.0, green: 69 / 255, blue: 0)) -> some View {
        GeometryReader { geometry in
            ZStack {
                if let uiImage = image {
                    Image(uiImage: uiImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                        .blur(radius: 45)
                        .scaleEffect(1.40)
                        .saturation(1.35)
                        .opacity(colorScheme == .dark
                            ? 0.82 + (0.10 * emphasis)
                            : 0.62 + (0.12 * emphasis))
                } else {
                    if colorScheme == .dark {
                        LinearGradient(
                            colors: [dynamicGradientTop(accent: accent), background],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    } else {
                        backgroundGradient
                    }
                }

                // Readability overlay — minimized for vibrant atmosphere
                if colorScheme == .dark {
                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.02 + (0.02 * emphasis)),
                            Color.black.opacity(0.06 + (0.06 * emphasis)),
                            Color.black.opacity(0.15 + (0.10 * emphasis))
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.20 + (0.06 * emphasis)),
                            Color.white.opacity(0.28 + (0.08 * emphasis)),
                            Color.white.opacity(0.38 + (0.08 * emphasis))
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }
}

extension MartianTheme {
    struct ListScaffold: ViewModifier {
        let flashOnAppear: Bool
        @Environment(\.miniPlayerClearance) private var miniPlayerClearance

        @ViewBuilder
        func body(content: Content) -> some View {
            let styled = content
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(MartianTheme.backgroundGradient.ignoresSafeArea())
                .toolbarBackground(MartianTheme.background, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                .safeAreaInset(edge: .bottom) {
                    Color.clear.frame(height: miniPlayerClearance)
                }
                .modifier(MartianTheme.BottomChromeContentFade())

            if flashOnAppear {
                if #available(iOS 17.0, *) {
                    styled.scrollIndicatorsFlash(onAppear: true)
                } else {
                    styled
                }
            } else {
                styled
            }
        }
    }

    struct BottomChromeContentFade: ViewModifier {
        @Environment(\.miniPlayerClearance) private var miniPlayerClearance
        func body(content: Content) -> some View {
            content.overlay(alignment: .bottom) {
                if miniPlayerClearance > 0 {
                LinearGradient(
                    stops: [
                        .init(color: MartianTheme.background.opacity(0), location: 0),
                        .init(color: MartianTheme.background.opacity(0), location: 0.24),
                        .init(color: MartianTheme.background.opacity(0.72), location: 0.72),
                        .init(color: MartianTheme.background.opacity(0.98), location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: MartianTheme.Layout.bottomChromeFadeHeight)
                .frame(maxWidth: .infinity)
                .offset(y: MartianTheme.Layout.bottomChromeFadeExtension)
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                }
            }
        }
    }

    struct RegularListRowInsets: ViewModifier {
        func body(content: Content) -> some View {
            content.listRowInsets(
                EdgeInsets(
                    top: MartianTheme.Layout.listRowInsetVertical,
                    leading: MartianTheme.Layout.listRowInsetHorizontal,
                    bottom: MartianTheme.Layout.listRowInsetVertical,
                    trailing: MartianTheme.Layout.listRowInsetHorizontal
                )
            )
        }
    }

    struct StandardRowSeparator: ViewModifier {
        let artworkSize: CGFloat
        @Environment(\.screenClass) private var screenClass

        func body(content: Content) -> some View {
            content.overlay(alignment: .bottom) {
                Rectangle()
                    .fill(MartianTheme.separator)
                    .frame(height: 0.5)
                    .padding(.leading, artworkSize > 0
                        ? Layout.rowTextLeading(for: screenClass, artworkSize: artworkSize)
                        : Layout.contentHorizontal(for: screenClass))
            }
        }
    }

    struct StandardListRow: ViewModifier {
        let artworkSize: CGFloat

        func body(content: Content) -> some View {
            content
                .modifier(StandardRowSeparator(artworkSize: artworkSize))
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
        }
    }

    struct SortContainer: ViewModifier {
        let screenClass: ScreenClass
        func body(content: Content) -> some View {
            content
                .padding(.horizontal, Layout.contentHorizontal(for: screenClass))
                .padding(.vertical, Layout.sortContainerVerticalPadding)
                .background(
                    RoundedRectangle(cornerRadius: Layout.rowCornerRadius, style: .continuous)
                        .fill(Fill.picker)
                )
                .padding(.horizontal, Layout.containerHorizontal(for: screenClass))
        }
    }

    struct RowSurface: ViewModifier {
        let contentPadding: CGFloat
        let flushArtwork: Bool
        let screenClass: ScreenClass
        var horizontalPadding: CGFloat? = nil

        func body(content: Content) -> some View {
            if flushArtwork {
                content
                    .padding(.trailing, horizontalPadding ?? Layout.contentHorizontal(for: screenClass))
            } else {
                content
                    .padding(.vertical, contentPadding)
                    .padding(.horizontal, horizontalPadding ?? Layout.contentHorizontal(for: screenClass))
            }
        }
    }
}

// MARK: - Screen-Class Environment Reader

private struct MartianScreenClassReader<Content: View>: View {
    @Environment(\.screenClass) private var screenClass
    let content: (MartianTheme.ScreenClass) -> Content

    init(@ViewBuilder content: @escaping (MartianTheme.ScreenClass) -> Content) {
        self.content = content
    }

    var body: some View {
        content(screenClass)
    }
}

// MARK: - Required Row Pattern
//
// Every content row (episodes, podcasts, discovery results) MUST follow this pattern:
//
// 1. The row component itself ends with `.martianRowSurface()`
//    — provides canonical list row padding + card background + 12px corner radius
//    — DO NOT manually apply .padding + .background + .cornerRadius
//
// 2a. Inside a List, the row call site uses:
//       .martianListRowInsetsRegular()   // 1.5px vertical, 16px horizontal (3px card gap)
//       .listRowSeparator(.hidden)
//       .listRowBackground(Color.clear)
//     and the List uses .martianListScaffold()
//
// 2b. Inside a ScrollView/VStack, the container uses:
//       VStack(spacing: MartianTheme.Layout.listCardGap)  // 3px
//       .padding(.horizontal, MartianTheme.Layout.listRowInsetHorizontal)
//     — DO NOT add extra .padding(.vertical) on the row; martianRowSurface already handles it
//
// 2c. Flush artwork rows (artwork left-edge flush with card, fixed square centered in row):
//       .martianRowSurface(flushArtwork: true)
//     Artwork: .frame(width: Layout.listRowArtworkSize, height: Layout.listRowArtworkSize).clipped()
//     Text VStack: add .padding(.vertical, Layout.listRowContentPadding) for breathing room

/// Width follows the current window size class, including iPad multitasking.
/// Existing row/header insets stay inside the column; this adds no padding.
private struct MartianReadableContent: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let maximumWidth: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: horizontalSizeClass == .regular ? maximumWidth : .infinity)
            .frame(maxWidth: .infinity)
    }
}

extension View {
    func martianReadableContent(maximumWidth: CGFloat = MartianTheme.Layout.readableContentWidth) -> some View {
        modifier(MartianReadableContent(maximumWidth: maximumWidth))
    }

    func martianListScaffold(flashOnAppear: Bool = false) -> some View {
        modifier(MartianTheme.ListScaffold(flashOnAppear: flashOnAppear))
    }

    func martianListStyle() -> some View {
        modifier(MartianTheme.ListScaffold(flashOnAppear: false))
    }

    func martianListRowInsetsRegular() -> some View {
        modifier(MartianTheme.RegularListRowInsets())
    }

    func martianSortContainer() -> some View {
        MartianScreenClassReader { screenClass in
            self.modifier(MartianTheme.SortContainer(screenClass: screenClass))
        }
    }

    func martianRowSurface(
        contentPadding: CGFloat = MartianTheme.Layout.listRowContentPadding,
        flushArtwork: Bool = false,
        horizontalPadding: CGFloat? = nil
    ) -> some View {
        MartianScreenClassReader { screenClass in
            self.modifier(MartianTheme.RowSurface(contentPadding: contentPadding, flushArtwork: flushArtwork, screenClass: screenClass, horizontalPadding: horizontalPadding))
        }
    }

    /// Adds bottom inset so scroll content clears the mini player + tab bar.
    /// Use on ScrollView-based screens (List uses martianListScaffold which already includes this).
    func martianMiniPlayerClearance() -> some View {
        modifier(MartianMiniPlayerClearance())
    }

    func martianListRow() -> some View {
        listRowBackground(MartianTheme.surface.opacity(0.9))
            .listRowSeparatorTint(MartianTheme.separator)
    }

    /// Desaturates finished artwork without changing text or metadata contrast.
    func martianPlayedArtwork(_ isPlayed: Bool) -> some View {
        saturation(isPlayed ? 0 : 1)
    }

    /// Canonical "played/finished" treatment for content rows.
    ///
    /// Applies a single, app-wide opacity reduction to the ENTIRE row (artwork, title,
    /// metadata, progress) when `isPlayed` is true, so finished content recedes uniformly
    /// and consistently across every list — episode lists, playlists, the Home/On-Deck
    /// feed, search, the add-to-playlist picker, and completed audiobooks.
    ///
    /// This is the single source of truth for the greyed-out look. Rows should NOT
    /// hand-roll `isPlayed ? textSecondary : textPrimary` title-only dimming.
    func martianPlayedState(_ isPlayed: Bool) -> some View {
        opacity(isPlayed ? MartianTheme.Layout.playedRowOpacity : 1)
    }

    /// List row for the shared row spec: no list insets (the row's own `martianRowSurface()` supplies the
    /// screen's content margin), a clear background, and a hairline separator that starts at the
    /// text's leading edge (`artworkSize` is the row's artwork width, 0 for rows without artwork).
    func martianStandardListRow(artworkSize: CGFloat = MartianTheme.Layout.rowArtworkSize) -> some View {
        modifier(MartianTheme.StandardListRow(artworkSize: artworkSize))
    }

    /// The same inset hairline for rows laid out outside a `List` (ScrollView stacks).
    func martianStandardRowSeparator(artworkSize: CGFloat = MartianTheme.Layout.rowArtworkSize) -> some View {
        modifier(MartianTheme.StandardRowSeparator(artworkSize: artworkSize))
    }

    /// Flat separator style — replaces the 3-modifier combination used in List rows.
    /// Applies zero insets, a visible bottom separator, and a clear row background.
    func martianSeparatorListRow() -> some View {
        self
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(MartianTheme.separator)
                    .frame(height: 0.5)
            }
            .martianListRowInsetsRegular()
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

struct MediaPrimaryTitleText: View {
    let text: String
    var lineLimit: Int? = 2
    var color: Color = MartianTheme.textPrimary

    var body: some View {
        Text(text)
            .font(MartianTheme.Typography.mediaPrimaryTitle)
            .foregroundColor(color)
            .lineLimit(lineLimit)
    }
}

struct MediaSecondaryIdentityText: View {
    let text: String
    var lineLimit: Int? = 1

    var body: some View {
        Text(text)
            .font(MartianTheme.Typography.mediaSecondaryIdentity)
            .foregroundColor(MartianTheme.textSecondary)
            .lineLimit(lineLimit)
    }
}

struct MediaMetaText: View {
    let text: String
    var lineLimit: Int? = 1
    var color: Color = MartianTheme.textSecondary

    var body: some View {
        Text(text)
            .font(MartianTheme.Typography.mediaMeta)
            .foregroundColor(color)
            .lineLimit(lineLimit)
    }
}

struct PodcastDescriptionText: View {
    let text: String
    var lineLimit: Int? = 2

    var body: some View {
        Text(text)
            .font(MartianTheme.Typography.rowDescription)
            .foregroundColor(MartianTheme.textSecondary)
            .lineLimit(lineLimit)
    }
}

struct MediaIdentityBlock: View {
    let title: String
    let secondary: String?
    var tertiary: String? = nil
    var titleLineLimit: Int? = 2
    var secondaryLineLimit: Int? = 1
    var tertiaryLineLimit: Int? = 2
    var secondaryAccessory: AnyView? = nil

    private var normalizedSecondary: String? {
        guard let secondary else { return nil }
        let trimmed = secondary.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var normalizedTertiary: String? {
        guard let tertiary else { return nil }
        let trimmed = tertiary.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MartianTheme.Layout.listRowTextVStackSpacing) {
            MediaPrimaryTitleText(text: title, lineLimit: titleLineLimit)

            if normalizedSecondary != nil || secondaryAccessory != nil {
                HStack(spacing: 6) {
                    if let normalizedSecondary {
                        MediaSecondaryIdentityText(text: normalizedSecondary, lineLimit: secondaryLineLimit)
                    }

                    if let secondaryAccessory {
                        secondaryAccessory
                    }
                }
            }

            if let normalizedTertiary {
                PodcastDescriptionText(text: normalizedTertiary, lineLimit: tertiaryLineLimit)
            }
        }
    }
}

struct PodcastTitleText: View {
    let text: String
    var lineLimit: Int? = 2
    var color: Color = MartianTheme.textPrimary

    var body: some View {
        MediaPrimaryTitleText(text: text, lineLimit: lineLimit, color: color)
    }
}

struct PodcastSecondaryText: View {
    let text: String
    var lineLimit: Int? = 1

    var body: some View {
        MediaSecondaryIdentityText(text: text, lineLimit: lineLimit)
    }
}

struct PodcastIdentityBlock: View {
    let title: String
    let secondary: String?
    var tertiary: String? = nil
    var titleLineLimit: Int? = 2
    var secondaryLineLimit: Int? = 1
    var tertiaryLineLimit: Int? = 2
    var secondaryAccessory: AnyView? = nil

    var body: some View {
        MediaIdentityBlock(
            title: title,
            secondary: secondary,
            tertiary: tertiary,
            titleLineLimit: titleLineLimit,
            secondaryLineLimit: secondaryLineLimit,
            tertiaryLineLimit: tertiaryLineLimit,
            secondaryAccessory: secondaryAccessory
        )
    }
}

struct PageSearchBar: View {
    private static let cornerRadius: CGFloat = 14

    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(MartianTheme.textSecondary)

            TextField(placeholder, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .foregroundColor(MartianTheme.textPrimary)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(MartianTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .fill(MartianTheme.surface.opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .stroke(MartianTheme.separator.opacity(0.35), lineWidth: 1)
        )
    }
}

struct MartianSymbolIcon: View {
    enum Role {
        case sectionHeader
        case headerAction
        case rowBadge
        case playerControl
    }

    let systemName: String
    let role: Role
    var tint: Color = MartianTheme.textSecondary

    var body: some View {
        switch role {
        case .sectionHeader:
            icon
                .foregroundStyle(tint.opacity(0.82))
                .frame(width: 18, height: 18)
        case .headerAction:
            icon
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .background(Circle().fill(MartianTheme.Fill.overlay))
                .overlay(Circle().stroke(tint.opacity(0.24), lineWidth: 1))
        case .rowBadge:
            icon
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(tint.opacity(0.14))
                )
        case .playerControl:
            icon
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
        }
    }

    private var icon: some View {
        Image(systemName: systemName)
            .font(font)
            .symbolRenderingMode(.monochrome)
    }

    private var font: Font {
        switch role {
        case .sectionHeader:
            return .system(size: 14, weight: .medium)
        case .headerAction:
            return .system(size: 19, weight: .semibold)
        case .rowBadge:
            return .system(size: 17, weight: .medium)
        case .playerControl:
            return .system(size: 29, weight: .semibold)
        }
    }
}

struct LibraryHeaderActionIcon: View {
    let systemImage: String
    var tint: Color = MartianTheme.textSecondary

    var body: some View {
        MartianSymbolIcon(systemName: systemImage, role: .headerAction, tint: tint)
    }
}

struct PageSearchEmptyState: View {
    @Environment(\.screenClass) private var screenClass
    let query: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 40))
                .foregroundColor(MartianTheme.textSecondary)

            Text("No results for \"\(query.trimmingCharacters(in: .whitespacesAndNewlines))\"")
                .font(MartianTheme.Typography.rowMeta)
                .foregroundColor(MartianTheme.textSecondary)

            Text(message)
                .font(MartianTheme.Typography.rowDescription)
                .foregroundColor(MartianTheme.textSecondary)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, MartianTheme.Layout.contentHorizontal(for: screenClass))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MartianMiniPlayerClearance: ViewModifier {
    @Environment(\.miniPlayerClearance) private var clearance
    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) { Color.clear.frame(height: clearance) }
            .modifier(MartianTheme.BottomChromeContentFade())
    }
}


/// The one filled primary-button style. The label colour is picked from the current accent's
/// luminance (black or white, whichever reads better) so contrast is at least 4.5:1 for every
/// accent swatch in light and dark.
struct MartianPrimaryButtonStyle: ButtonStyle {
    @Environment(\.appAccent) private var appAccent
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(MartianTheme.readableForeground(on: appAccent, colorScheme: colorScheme))
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(appAccent, in: Capsule())
            .contentShape(Capsule())
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.8 : 1))
    }
}

extension ButtonStyle where Self == MartianPrimaryButtonStyle {
    static var martianPrimary: MartianPrimaryButtonStyle { MartianPrimaryButtonStyle() }
}
