import XCTest

/// A Mac's question that reached this iPhone while Yab was in the back: its
/// push wakes Yab there, the person taps the notification later, and the
/// tray has to be standing over the page, not left under the screen's edge.
final class ApprovalBackTests: XCTestCase {
    private let app = XCUIApplication()

    private func openAfterTheBack(_ state: String) {
        XCTAssertTrue(Atlas.launch(app, state: state, ready: Atlas.readyFolder(), still: false), "\(state) never settled")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
        // The question comes a second after, and Yab is suspended again.
        Thread.sleep(forTimeInterval: 8)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        Thread.sleep(forTimeInterval: 3)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = state
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func assertTrayUp(_ button: String) {
        let yes = app.descendants(matching: .any)["approval.yes"].firstMatch
        XCTAssertTrue(yes.waitForExistence(timeout: 5), "no tray over the page")
        XCTAssertTrue(app.frame.contains(yes.frame), "the tray's button is off the screen: \(yes.frame)")
        XCTAssertTrue(yes.isHittable, "the tray's button can't be pressed")
        XCTAssertTrue(yes.label.contains(button), "the tray asks something else: \(yes.label)")
    }

    func testAQuestionThatCameInTheBackIsUpWhenYabOpens() {
        openAfterTheBack("approval.back")
        assertTrayUp("Send")
    }

    /// Enable AI off on the iPhone took the whole layer away, while the
    /// Mac's alerts still came.
    func testAQuestionIsUpWithAIOffOnTheIPhone() {
        XCTAssertTrue(Atlas.launch(app, state: "approval.aioff", ready: Atlas.readyFolder(), still: false), "the state never settled")
        Thread.sleep(forTimeInterval: 2)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "approval.aioff"
        shot.lifetime = .keepAlways
        add(shot)
        assertTrayUp("Send")
    }

    /// A private tab in front hid every question: its notification opened
    /// Yab to the page alone.
    func testAQuestionIsUpOverAPrivatePage() {
        XCTAssertTrue(Atlas.launch(app, state: "approval.private", ready: Atlas.readyFolder(), still: false,
                                   extra: ["-YabPrivateLockTestAuthentication", "off"]), "the state never settled")
        Thread.sleep(forTimeInterval: 2)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "approval.private"
        shot.lifetime = .keepAlways
        add(shot)
        assertTrayUp("Send")
    }

    /// Private locked again: neither the tray nor its yes stands over the
    /// lock, or in front of Face ID; unlocked, the question is there.
    func testAQuestionNeverStandsOverTheLockOfAPrivatePage() {
        XCTAssertTrue(Atlas.launch(app, state: "approval.private", ready: Atlas.readyFolder(), still: false,
                                   extra: ["-YabPrivateLockTestAuthentication", "allow,cancel,allow"]), "the state never settled")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
        app.activate()
        let unlock = app.buttons["private.unlock"]
        XCTAssertTrue(unlock.waitForExistence(timeout: 10), "Private came back unlocked")
        let tray = app.descendants(matching: .any)["approval.tray"].firstMatch
        let yes = app.descendants(matching: .any)["approval.yes"].firstMatch
        Thread.sleep(forTimeInterval: 1)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "approval.private locked"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertFalse(tray.exists, "the tray stands over the lock")
        XCTAssertFalse(yes.exists)
        XCTAssertTrue(unlock.isHittable)
        unlock.tap()
        XCTAssertTrue(app.staticTexts["Private is still locked."].waitForExistence(timeout: 5))
        XCTAssertFalse(tray.exists, "a cancelled Face ID let the tray through")
        unlock.tap()
        assertTrayUp("Send")
    }

    func testTheQuestionThatWaitsTakesThePlaceOfOneAnsweredOnTheMac() {
        openAfterTheBack("approval.back.next")
        assertTrayUp("Pay")
    }
}
