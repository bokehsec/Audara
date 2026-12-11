import XCTest

/// Measures the real player screen (header, banner, page) against the physical window, so an
/// overflow at the bottom is caught. Uses the DEBUG-only `-uiTestPlayerFixture` launch fixture.
final class WatchPlayerFitUITests: XCTestCase {
    private let bottomMargin: CGFloat = 8
    private let longTitle = "The Extraordinary Adventures of a Traveller Beyond the Stars"

    override func setUpWithError() throws { continueAfterFailure = true }

    @MainActor func testLongTitleWithoutBanner() throws { try run("longTitle-noBanner", title: longTitle, banner: false) }
    @MainActor func testLongTitleWithBanner() throws { try run("longTitle-banner", title: longTitle, banner: true) }
    @MainActor func testShortTitleWithoutBanner() throws { try run("dune-noBanner", title: "Dune", banner: false) }
    @MainActor func testShortTitleWithBanner() throws { try run("dune-banner", title: "Dune", banner: true) }

    @MainActor
    private func run(_ name: String, title: String, banner: Bool) throws {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTestPlayerFixture"]
        app.launchEnvironment["UITEST_PLAYER_TITLE"] = title
        app.launchEnvironment["UITEST_PLAYER_BANNER"] = banner ? "1" : "0"
        app.launch()

        let back = app.buttons["Back"]
        XCTAssertTrue(back.waitForExistence(timeout: 15), "Player did not appear")
        sleep(2) // let layout settle

        let window = app.windows.firstMatch
        let windowFrame = window.frame
        func button(_ format: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: format)).firstMatch
        }
        let controls: [(String, XCUIElement)] = [
            ("Back", app.buttons["Back"]),
            ("Source/mode", button("label CONTAINS[c] 'Choose source'")),
            ("Skip back", button("label CONTAINS[c] 'back' AND NOT label == 'Back'")),
            ("Play", button("label == 'Play' OR label == 'Pause'")),
            ("Skip forward", button("label CONTAINS[c] 'forward'")),
            ("Sleep timer", button("label CONTAINS[c] 'Sleep timer'")),
            ("Playback speed", button("label CONTAINS[c] 'Playback speed'")),
        ]

        var report = "window: \(windowFrame)\nbanner: \(banner) title: \(title)\n"
        for (label, el) in controls {
            XCTAssertTrue(el.waitForExistence(timeout: 5), "\(label) missing")
            let f = el.frame
            report += "\(label) [\(el.label)] frame=\(f) maxY=\(f.maxY)\n"
            XCTAssertTrue(el.isHittable, "\(label) not hittable")
            XCTAssertGreaterThanOrEqual(f.minY, 0, "\(label) above the top")
            XCTAssertLessThanOrEqual(f.maxY, windowFrame.height - bottomMargin,
                                     "\(label) runs off the bottom (maxY \(f.maxY), window \(windowFrame.height))")
        }
        if banner {
            XCTAssertTrue(button("label CONTAINS[c] 'Play on Watch'").exists, "Play-on-Watch capsule missing")
        }
        report += "-- all buttons --\n" + app.buttons.allElementsBoundByIndex.map { "\($0.label) \($0.frame)" }.joined(separator: "\n")

        let shot = window.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let out = ProcessInfo.processInfo.environment["WATCH_FIT_OUT"], !out.isEmpty {
            let dir = URL(fileURLWithPath: out, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: dir.appendingPathComponent("\(name).png"))
            try? report.write(to: dir.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
        }
        print("WATCHFIT \(name)\n\(report)")
    }
}
