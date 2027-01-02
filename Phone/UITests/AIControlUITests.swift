import XCTest

final class AIControlUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launch(_ state: String, suite: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-YabWorld", "mira", "-YabState", state, "-YabSettingsSuite", suite, "-YabNoAnim", "YES"]
        app.launch()
        return app
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    func testTheNativeSwitchPersistsAcrossRelaunchAndRestoresProviderRows() {
        let suite = "ai-switch-\(UUID())"
        let app = launch("settings.ai.on", suite: suite)
        let toggle = app.switches["settings.row.ai.enabled"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 15))
        XCTAssertEqual(toggle.value as? String, "1")
        XCTAssertTrue(app.buttons["settings.row.aboutPage"].exists)
        shot(app, "AI enabled")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(app.buttons["settings.row.aboutPage"].exists)
        XCTAssertFalse(app.buttons["settings.row.agent"].exists)
        shot(app, "AI disabled")
        app.terminate()

        let reopened = launch("settings.ai.saved", suite: suite)
        let kept = reopened.switches["settings.row.ai.enabled"]
        XCTAssertTrue(kept.waitForExistence(timeout: 15))
        XCTAssertEqual(kept.value as? String, "0", "Off must survive an actual process restart")
        kept.tap()
        XCTAssertEqual(kept.value as? String, "1")
        XCTAssertTrue(reopened.buttons["settings.row.aboutPage"].waitForExistence(timeout: 3))
        XCTAssertTrue(reopened.buttons["settings.row.agent"].exists)
        shot(reopened, "AI re-enabled after restart")
    }
}
