import XCTest
import SwiftUI
@testable import Audara

final class PlayerSheetsTests: XCTestCase {
    private let us = Locale(identifier: "en_US")

    func testSpeedLabelsUseMultiplicationSign() {
        XCTAssertEqual(PlayerDisplayText.speedLabel(1.0, locale: us), "1×")
        XCTAssertEqual(PlayerDisplayText.speedLabel(1.25, locale: us), "1.25×")
        XCTAssertEqual(PlayerDisplayText.speedLabel(0.8, locale: us), "0.8×")
        XCTAssertEqual(PlayerDisplayText.speedLabel(1.1, locale: us), "1.1×")
        for preset in PlayerDisplayText.speedPresets {
            XCTAssertFalse(PlayerDisplayText.speedLabel(preset, locale: us).contains("x"))
        }
    }

    func testSpeedPresetsAreSortedAndWithinEngineRange() {
        let presets = PlayerDisplayText.speedPresets
        XCTAssertEqual(presets, presets.sorted())
        XCTAssertEqual(Set(presets).count, presets.count)
        XCTAssertGreaterThanOrEqual(presets.first ?? 0, 0.5)
        XCTAssertLessThanOrEqual(presets.last ?? 9, 2.0)
        XCTAssertTrue(presets.contains(1.0))
    }

    func testCurrentSpeedMatchIsToleranceBased() {
        XCTAssertTrue(PlayerDisplayText.isCurrentSpeed(1.1, current: 1.1000001))
        XCTAssertFalse(PlayerDisplayText.isCurrentSpeed(1.2, current: 1.25))
    }

    func testSubtitlePrefersAuthor() {
        XCTAssertEqual(PlayerDisplayText.subtitle(author: "Ursula K. Le Guin", fallback: "Audiobook"), "Ursula K. Le Guin")
        XCTAssertEqual(PlayerDisplayText.subtitle(author: "  ", fallback: "Audiobook"), "Audiobook")
        XCTAssertEqual(PlayerDisplayText.subtitle(author: nil, fallback: "Audiobook"), "Audiobook")
    }

    func testSingleGenericSegmentHidesDetailLine() {
        XCTAssertNil(PlayerDisplayText.sectionDetail(kindLabel: "Segment", index: 0, count: 1, title: "Segment 1"))
        XCTAssertNil(PlayerDisplayText.sectionDetail(kindLabel: "Segment", index: 0, count: 1, title: nil))
    }

    func testGenericTitleIsNotRepeated() {
        XCTAssertEqual(PlayerDisplayText.sectionDetail(kindLabel: "Segment", index: 1, count: 5, title: "Segment 2"), "Segment 2 of 5")
        XCTAssertEqual(PlayerDisplayText.sectionDetail(kindLabel: "Chapter", index: 2, count: 12, title: "Chapter 3"), "Chapter 3 of 12")
    }

    func testRealTitlesAreKept() {
        XCTAssertEqual(PlayerDisplayText.sectionDetail(kindLabel: "Chapter", index: 1, count: 12, title: "The Storm"), "Chapter 2 of 12 · The Storm")
        XCTAssertEqual(PlayerDisplayText.sectionDetail(kindLabel: "Chapter", index: 0, count: 1, title: "Prologue"), "Prologue")
    }

    func testBookmarkTitleDropsTrailingTime() {
        XCTAssertEqual(BookmarkDisplay.title("Last Played – 0:55"), "Last Played")
        XCTAssertEqual(BookmarkDisplay.title("Bookmark at 1:02:03"), "Bookmark")
        XCTAssertEqual(BookmarkDisplay.title("Great quote"), "Great quote")
        XCTAssertEqual(BookmarkDisplay.title(nil), "Bookmark")
    }

    func testAccentSwatchNamesAreDistinctAndKeepIdentifiers() {
        for scheme in [ColorScheme.dark, .light] {
            let names = AccentColorOption.allCases.map { $0.swatchName(for: scheme) }
            XCTAssertEqual(Set(names).count, names.count)
            XCTAssertFalse(names.contains("Blue"))
        }
        XCTAssertEqual(AccentColorOption.nativeBlue.swatchName(for: .dark), "Periwinkle")
        XCTAssertEqual(AccentColorOption.nativeBlue.rawValue, "nativeBlue")
        XCTAssertEqual(AccentColorOption.cobaltBlue.rawValue, "cobaltBlue")
    }

    @MainActor
    func testArtworkTransitionOnlyFromSettledMiniPlayer() {
        let model = PlayerPresentationViewModel()
        let start = Date()
        model.showMiniPlayer(now: start)
        model.presentFullScreenPlayer(now: start.addingTimeInterval(0.1))
        XCTAssertFalse(model.artworkTransitionEnabled, "a mini player still animating in is no artwork source")

        model.showMiniPlayer(now: start) // already mini: keeps its original timestamp
        model.dismissFullScreenPlayer()
        model.presentFullScreenPlayer(now: Date().addingTimeInterval(1))
        XCTAssertTrue(model.artworkTransitionEnabled)

        model.hideMiniPlayer()
        model.presentFullScreenPlayer()
        XCTAssertFalse(model.artworkTransitionEnabled, "no mini player on screen")

        model.showMiniPlayer()
        model.expandFromMini()
        XCTAssertTrue(model.artworkTransitionEnabled, "tapping the mini player always morphs")
    }
}
