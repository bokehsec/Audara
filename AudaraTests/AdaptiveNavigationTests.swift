import XCTest
import SwiftUI
@testable import Audara

@MainActor
final class AdaptiveNavigationTests: XCTestCase {

    // MARK: Layout decision

    func testLayoutIsCompactOnIPhoneEvenWhenRegularAndWide() {
        // iPhone Pro Max landscape reports a regular width; it keeps the tab layout.
        XCTAssertEqual(
            AdaptiveLayoutMode.resolve(isPad: false, horizontalSizeClass: .regular, windowWidth: 932, dynamicTypeSize: .large),
            .compact
        )
    }

    func testLayoutIsWideForFullScreenIPadInBothOrientations() {
        for width: CGFloat in [1032, 1376, 834, 1194] {
            XCTAssertEqual(
                AdaptiveLayoutMode.resolve(isPad: true, horizontalSizeClass: .regular, windowWidth: width, dynamicTypeSize: .large),
                .wide, "width \(width)"
            )
        }
    }

    func testLayoutFallsBackToCompactForNarrowIPadWindows() {
        // Slide Over and narrow Split View report a compact size class.
        XCTAssertEqual(
            AdaptiveLayoutMode.resolve(isPad: true, horizontalSizeClass: .compact, windowWidth: 375, dynamicTypeSize: .large),
            .compact
        )
        // A regular but narrow Stage Manager window.
        XCTAssertEqual(
            AdaptiveLayoutMode.resolve(isPad: true, horizontalSizeClass: .regular, windowWidth: 678, dynamicTypeSize: .large),
            .compact
        )
        XCTAssertEqual(
            AdaptiveLayoutMode.resolve(isPad: true, horizontalSizeClass: nil, windowWidth: 1376, dynamicTypeSize: .large),
            .compact
        )
    }

    func testAccessibilityTextNeedsAWiderWindowBeforeGoingWide() {
        XCTAssertEqual(
            AdaptiveLayoutMode.resolve(isPad: true, horizontalSizeClass: .regular, windowWidth: 1032, dynamicTypeSize: .accessibility3),
            .compact
        )
        XCTAssertEqual(
            AdaptiveLayoutMode.resolve(isPad: true, horizontalSizeClass: .regular, windowWidth: 1376, dynamicTypeSize: .accessibility5),
            .wide
        )
    }

    // MARK: Destination survives the layout switch

    func testDestinationAndSelectionLiveInOneModelUsedByBothLayouts() {
        let navigation = AdaptiveNavigationModel()
        let book = UUID()
        let show = UUID()

        // Wide: pick Audiobooks and a book in the sidebar layout.
        navigation.sidebarSelection = .audiobooks
        navigation.selectAudiobook(book)
        navigation.selectPodcast(show)

        // Compact reads the same model: the tab bar shows Audiobooks.
        XCTAssertEqual(navigation.compactTab, .library)

        // Back to wide: destination and selections are unchanged.
        XCTAssertEqual(navigation.sidebarSelection, .audiobooks)
        XCTAssertEqual(navigation.selectedAudiobookID, book)
        XCTAssertEqual(navigation.selectedPodcastID, show)
    }

    func testSettingsMapsToHomeInCompactAndReturnsInWide() {
        let navigation = AdaptiveNavigationModel()
        navigation.sidebarSelection = .podcasts
        navigation.sidebarSelection = .settings

        XCTAssertEqual(navigation.compactTab, .podcasts, "compact keeps the last main destination")
        XCTAssertEqual(navigation.sidebarSelection, .settings)

        // Choosing a tab in compact leaves Settings.
        navigation.compactTab = .discover
        XCTAssertEqual(navigation.sidebarSelection, .discover)
        XCTAssertFalse(navigation.isSettingsSelected)
    }

    func testEverySidebarDestinationRoundTripsThroughItsTab() {
        for destination in SidebarDestination.allCases where destination != .settings {
            XCTAssertEqual(SidebarDestination(tab: destination.tab), destination)
        }
        XCTAssertEqual(
            Set(SidebarDestination.allCases.map(\.accessibilityIdentifier)).count,
            SidebarDestination.allCases.count
        )
    }

    // MARK: Selection resolution

    func testDeletedOrFilteredBookSelectionClears() {
        let navigation = AdaptiveNavigationModel()
        let kept = UUID(), removed = UUID()

        navigation.selectAudiobook(kept)
        navigation.resolveAudiobookSelection(availableIDs: [removed, kept])
        XCTAssertEqual(navigation.selectedAudiobookID, kept, "a book still in the list stays selected")

        navigation.resolveAudiobookSelection(availableIDs: [removed])
        XCTAssertNil(navigation.selectedAudiobookID, "a deleted or filtered-out book leaves the detail")

        navigation.resolveAudiobookSelection(availableIDs: [])
        XCTAssertNil(navigation.selectedAudiobookID)
    }

    func testUnsubscribedShowSelectionClearsWithoutTouchingTheBookSelection() {
        let navigation = AdaptiveNavigationModel()
        let book = UUID(), show = UUID()
        navigation.selectAudiobook(book)
        navigation.selectPodcast(show)

        navigation.resolvePodcastSelection(availableIDs: [])

        XCTAssertNil(navigation.selectedPodcastID)
        XCTAssertEqual(navigation.selectedAudiobookID, book)
        XCTAssertEqual(navigation.destination, .home, "resolving never changes the destination")
    }

    func testResolvedSelectionWithNothingSelectedStaysEmpty() {
        XCTAssertNil(AdaptiveNavigationModel.resolvedSelection(nil, availableIDs: [UUID()]))
    }

    // MARK: Playback surfaces

    func testWideExpandedPlayerShowsInDetailAndHidesTheDock() {
        let chrome = PlaybackChromeLayout.resolve(layout: .wide, hasCurrentItem: true, presentationState: .expanded)
        XCTAssertTrue(chrome.showsPlayerInDetail)
        XCTAssertFalse(chrome.showsDock, "only one set of playback controls at a time")
        XCTAssertFalse(chrome.showsFullScreenPlayer)
    }

    func testWideBrowsingKeepsTheDock() {
        let chrome = PlaybackChromeLayout.resolve(layout: .wide, hasCurrentItem: true, presentationState: .mini)
        XCTAssertTrue(chrome.showsDock)
        XCTAssertFalse(chrome.showsPlayerInDetail)
        XCTAssertFalse(chrome.showsFullScreenPlayer)
    }

    func testCompactKeepsTheFullScreenPlayer() {
        let expanded = PlaybackChromeLayout.resolve(layout: .compact, hasCurrentItem: true, presentationState: .expanded)
        XCTAssertTrue(expanded.showsFullScreenPlayer)
        XCTAssertFalse(expanded.showsPlayerInDetail)
        XCTAssertFalse(expanded.showsDock)

        let browsing = PlaybackChromeLayout.resolve(layout: .compact, hasCurrentItem: true, presentationState: .mini)
        XCTAssertEqual(browsing, PlaybackChromeLayout(showsDock: true, showsPlayerInDetail: false, showsFullScreenPlayer: false))
    }

    func testNothingLoadedShowsNoDock() {
        for layout in [AdaptiveLayoutMode.compact, .wide] {
            let chrome = PlaybackChromeLayout.resolve(layout: layout, hasCurrentItem: false, presentationState: .mini)
            XCTAssertFalse(chrome.showsDock)
            XCTAssertEqual(
                PlaybackChromeLayout.resolve(layout: layout, hasCurrentItem: false, presentationState: .hidden),
                PlaybackChromeLayout(showsDock: false, showsPlayerInDetail: false, showsFullScreenPlayer: false)
            )
        }
    }

    func testExpandedPlayerFollowsTheLayoutSwitchWithoutChangingPresentation() {
        // Resizing while Now Playing is open: the same presentation state moves between surfaces.
        let wide = PlaybackChromeLayout.resolve(layout: .wide, hasCurrentItem: true, presentationState: .expanded)
        let compact = PlaybackChromeLayout.resolve(layout: .compact, hasCurrentItem: true, presentationState: .expanded)
        XCTAssertTrue(wide.showsPlayerInDetail && !wide.showsFullScreenPlayer)
        XCTAssertTrue(compact.showsFullScreenPlayer && !compact.showsPlayerInDetail)
    }

    // MARK: Home columns

    func testHomeUsesTwoColumnsOnlyWhenWideAndBothSectionsFit() {
        func columns(_ layout: AdaptiveLayoutMode, _ width: CGFloat, _ size: DynamicTypeSize = .large,
                     continueListening: Bool = true, onDeck: Bool = true) -> Bool {
            HomeColumnLayout.usesTwoColumns(layout: layout, availableWidth: width, dynamicTypeSize: size,
                                            hasContinueListening: continueListening, hasOnDeck: onDeck)
        }
        XCTAssertTrue(columns(.wide, 1_000))
        XCTAssertFalse(columns(.wide, 650), "portrait detail column is too narrow")
        XCTAssertFalse(columns(.compact, 1_000), "compact never splits Home")
        XCTAssertFalse(columns(.wide, 1_000, continueListening: false))
        XCTAssertFalse(columns(.wide, 1_000, onDeck: false))
        XCTAssertFalse(columns(.wide, 1_000, .accessibility2), "largest text needs wider columns")
        XCTAssertTrue(columns(.wide, 1_200, .accessibility2))
    }
}
