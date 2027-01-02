import XCTest

/// Real drags in All Tabs over a large, isolated profile and loopback pages.
final class ManyTabsCloseUITests: XCTestCase {
    func testEightCardsCloseInAProfileWith512Tabs() throws {
        continueAfterFailure = false
        let site = try GoingBackSite()
        let ready = expectation(description: "loopback pages ready")
        site.ready = { ready.fulfill() }
        site.start()
        wait(for: [ready], timeout: 10)
        defer { site.stop() }
        let folder = URL(fileURLWithPath: "/tmp/yab-many-tabs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tabs: [[String: Any]] = (0..<512).map { n in
            ["id": "tab-\(n)", "title": "Page \(n)", "site": "Loopback", "icon": "globe", "url": site.url("/one").absoluteString]
        }
        let profile: [String: Any] = ["version": 1, "spaceID": "s", "navigation": [String: Any](), "visits": [Any](), "spaces": [
            ["id": "s", "name": "Many Tabs", "emoji": "", "tint": [240, 240, 240], "today": tabs, "current": "tab-511"]
        ]]
        let file = folder.appendingPathComponent("profile.json")
        try JSONSerialization.data(withJSONObject: profile).write(to: file)
        let app = XCUIApplication()
        app.launchArguments = ["-YabProfileDirectory", folder.path, "-YabURL", site.url("/one").absoluteString,
                               "-YabNoAnim", "NO", "-YabTabWarmup", "NO"]
        app.launchEnvironment = ["YAB_TEST": "1", "YAB_HAPTICS_SILENT": "1"]
        app.launch()
        defer { app.terminate() }
        app.passWelcome()
        if app.textFields["field.input"].waitForExistence(timeout: 5) {
            XCTAssertTrue(app.closeField(), "New Tab's field stayed over the page")
        }
        // Up on the plate, slow and then quick: All Tabs both times, one deck
        // (2026-12-25: with many tabs the cards fanned out mirrored).
        let plate = app.descendants(matching: .any)["chrome.plate"].firstMatch
        let gallery = app.descendants(matching: .any)["tabs.gallery"].firstMatch
        // The welcome ends on New Tab, and its field put away is no page:
        // the newest card brings one in front.
        func front() {
            // By place: asking XCUITest for each of 512 cards takes minutes.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.6)).tap()
            XCTAssertTrue(gallery.waitForNonExistence(timeout: 10))
        }
        app.buttons["chrome.plus"].tap()
        XCTAssertTrue(gallery.waitForExistence(timeout: 10))
        front()
        XCTAssertTrue(app.webViews.staticTexts["Page one"].waitForExistence(timeout: 15))
        XCTAssertTrue(plate.waitForExistence(timeout: 10))
        let slow = plate.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        slow.press(forDuration: 0.1, thenDragTo: slow.withOffset(CGVector(dx: 0, dy: -300)), withVelocity: 160, thenHoldForDuration: 0.1)
        XCTAssertTrue(gallery.waitForExistence(timeout: 10))
        front()
        let quick = plate.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        quick.press(forDuration: 0, thenDragTo: quick.withOffset(CGVector(dx: 0, dy: -120)), withVelocity: 2400, thenHoldForDuration: 0)
        XCTAssertTrue(gallery.waitForExistence(timeout: 10), "a quick pull is All Tabs too")
        XCTAssertFalse(app.textFields["field.input"].exists, "not the list")
        func count() -> Int {
            guard let data = try? Data(contentsOf: file),
                  let profile = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let spaces = profile["spaces"] as? [[String: Any]] else { return -1 }
            return spaces.reduce(0) { $0 + (($1["today"] as? [[String: Any]])?.count ?? 0) }
        }
        func shot(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        XCTAssertEqual(count(), 512)
        shot("512 tabs before closing")
        for n in 0..<8 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -240)), withVelocity: .fast, thenHoldForDuration: 0)
            let deadline = Date().addingTimeInterval(10)
            while count() != 511 - n && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            XCTAssertEqual(count(), 511 - n, "each drag must close exactly one card")
        }
        shot("504 tabs after eight close drags")
    }
}
