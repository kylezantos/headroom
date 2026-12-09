import XCTest

/// The Usage screen's pill strip and header Refresh button on iPhone Simulator.
@MainActor
final class MenuBarStripUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testMenuBarStripAppearsTapsAndTogglesInSettings() {
        app = makeDemoApp()
        app.launch()

        let strip = app.descendants(matching: .any)["headroom.menubar.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 8), "Menu bar strip should appear on Usage screen")
        let claudePill = app.buttons["headroom.menubar.pill.claude"]
        XCTAssertTrue(claudePill.waitForExistence(timeout: 4), "Claude pill should appear in menu bar strip")
        claudePill.tap()

        // Header Refresh button is hittable and doesn't leave a spinner
        let refresh = app.buttons["headroom.refresh"]
        XCTAssertTrue(refresh.exists && refresh.isHittable)
        refresh.tap()
        XCTAssertEqual(app.activityIndicators.count, 0)

        // Toggle Show menu bar strip off in Settings and verify strip disappears
        app.buttons["headroom.settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let toggle = app.switches["headroom.settings.menuBarStrip"]
        scrollTo(toggle)
        XCTAssertTrue(toggle.waitForExistence(timeout: 4))
        toggle.switches.firstMatch.tap()
        app.buttons["Done"].tap()
        XCTAssertFalse(strip.waitForExistence(timeout: 2), "Menu bar strip should hide when toggled off")

        // Restore toggle so subsequent UI test runs start clean
        app.buttons["headroom.settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        scrollTo(toggle)
        toggle.switches.firstMatch.tap()
        app.buttons["Done"].tap()
    }

    /// "Usage" must not truncate at iPhone width at the largest Dynamic Type size with
    /// Refresh and Settings beside it.
    func testUsageHeaderDoesNotTruncateAtXXLDynamicType() {
        app = makeDemoApp(extraArgs: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"])
        app.launch()

        let heading = app.staticTexts["Usage"]
        XCTAssertTrue(heading.waitForExistence(timeout: 8))
        XCTAssertEqual(heading.label, "Usage")
        XCTAssertTrue(app.buttons["headroom.refresh"].isHittable)
        XCTAssertTrue(app.buttons["headroom.settings"].isHittable)
        XCTAssertGreaterThan(heading.frame.width, 60, "Usage title collapsed unexpectedly")
        XCTAssertLessThan(heading.frame.maxX, app.buttons["headroom.refresh"].frame.minX)
    }

    private func makeDemoApp(extraArgs: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--demo"] + extraArgs
        return app
    }

    private func scrollTo(_ element: XCUIElement) {
        for _ in 0..<6 where !(element.exists && element.isHittable) {
            app.swipeUp()
        }
    }
}
