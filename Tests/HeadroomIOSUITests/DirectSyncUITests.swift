import XCTest

/// Verifies the Direct Sync route label in the status line and the pairing sheet on iPhone
/// Simulator (P1-13..P1-15). The menu bar strip and header Refresh are covered by
/// `MenuBarStripUITests`.
@MainActor
final class DirectSyncUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// P1-13/P1-14: the Direct Sync route label folds into the status line's resting text.
    func testDirectRouteLabelShowsInTheStatusLine() {
        app = makeDemoApp(extraArgs: ["--demo-direct-route", "tailscale"])
        app.launch()

        let statusLine = app.descendants(matching: .any)["headroom.status-line"]
        XCTAssertTrue(statusLine.waitForExistence(timeout: 8))
        XCTAssertTrue(statusLine.label.contains("Tailscale"), "Expected Tailscale in status line, got \(statusLine.label)")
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
}
