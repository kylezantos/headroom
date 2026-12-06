import XCTest

/// Verifies Direct Sync pairing UI, Menu Bar Vessel Strip, header Refresh button, route label,
/// and XXL Dynamic Type non-truncation on iPhone Simulator (R6-R11, P1-13..P1-15).
@MainActor
final class DirectSyncAndMenuBarUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testMenuBarStripAppearsTapsAndTogglesInSettings() {
        app = makeDemoApp(extraArgs: ["--demo-direct-route", "tailscale"])
        app.launch()

        let strip = app.descendants(matching: .any)["headroom.menubar.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 8), "Menu bar strip should appear on Usage screen")
        let claudePill = app.buttons["headroom.menubar.pill.claude"]
        XCTAssertTrue(claudePill.waitForExistence(timeout: 4), "Claude pill should appear in menu bar strip")
        claudePill.tap()

        // Route suffix appears inside CheckNowStatusLine resting text (P1-13/P1-14)
        let statusLine = app.descendants(matching: .any)["headroom.status-line"]
        XCTAssertTrue(statusLine.exists)
        XCTAssertTrue(statusLine.label.contains("Tailscale"), "Expected Tailscale in status line, got \(statusLine.label)")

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

    /// P1-13: "Usage" title must not truncate at iPhone width even at XXL Dynamic Type with
    /// Refresh + Settings buttons beside it.
    func testUsageHeaderDoesNotTruncateAtXXLDynamicType() {
        app = makeDemoApp(extraArgs: [
            "--demo-direct-route", "tailscale",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL",
        ])
        app.launch()

        let heading = app.staticTexts["Usage"]
        XCTAssertTrue(heading.waitForExistence(timeout: 8))
        XCTAssertEqual(heading.label, "Usage")
        XCTAssertTrue(app.buttons["headroom.refresh"].isHittable)
        XCTAssertTrue(app.buttons["headroom.settings"].isHittable)
        XCTAssertGreaterThan(heading.frame.width, 60, "Usage title collapsed unexpectedly")
        XCTAssertLessThan(heading.frame.maxX, app.buttons["headroom.refresh"].frame.minX)
    }

    /// P1-15: Status screens offer equal-width "Pair with Mac" button opening PairMacSheetView,
    /// and pasting a pairing URL auto-splits host and code.
    func testStatusScreenOpensPairSheetAndAutoSplitsPairingURL() {
        app = XCUIApplication()
        app.launchEnvironment["HEADROOM_UI_TEST_STATE"] = "waiting"
        app.launch()

        let pairButton = app.buttons["headroom.status.pairMac"]
        XCTAssertTrue(pairButton.waitForExistence(timeout: 8))
        let primary = app.buttons["headroom.status.primary"]
        let demo = app.buttons["headroom.demo.enter"]
        XCTAssertEqual(pairButton.frame.width, primary.frame.width, accuracy: 1)
        XCTAssertEqual(pairButton.frame.width, demo.frame.width, accuracy: 1)

        pairButton.tap()
        XCTAssertTrue(app.navigationBars["Pair with Mac"].waitForExistence(timeout: 5))

        let hostField = app.textFields["headroom.pair.hostField"]
        let codeField = app.textFields["headroom.pair.codeField"]
        let submit = app.buttons["headroom.pair.submit"]
        XCTAssertTrue(hostField.waitForExistence(timeout: 4))
        XCTAssertFalse(submit.isEnabled)

        hostField.tap()
        hostField.typeText("https://mac.tail99.ts.net/#token=ABCD-EFGH-JKLM")
        XCTAssertEqual(hostField.value as? String, "https://mac.tail99.ts.net")
        XCTAssertEqual(codeField.value as? String, "ABCD-EFGH-JKLM")
        XCTAssertTrue(submit.isEnabled)

        app.buttons["headroom.pair.cancel"].tap()
        XCTAssertTrue(pairButton.waitForExistence(timeout: 4))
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
