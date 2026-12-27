import XCTest
@testable import YabPhone

/// What the first run leaves behind it. The chain (Welcome/FirstRun) ends by
/// handing the screen to New Tab's own search sheet, so the field there is
/// the end of the flow and not a second one scheduled over home: nothing is
/// opened as a page on the way, and the welcome is gone.
@MainActor
final class WelcomeCompletionTests: XCTestCase {
    func testTheHandOverLeavesTheSearchFieldAndNothingElse() async throws {
        let run = FirstRun.shared
        let saved = (SettingsStore.shared.welcomed, SettingsUI.shared.welcomeForced)
        defer {
            run.reset()
            SettingsStore.shared.welcomed = saved.0
            SettingsUI.shared.welcomeForced = saved.1
        }
        let app = AppModel(world: try World.load(named: "empty"))
        run.reset()
        SettingsUI.shared.welcomeForced = true
        run.pretend(.makeDefault, .init(mac: .found, isDefault: true))
        run.holds = false
        run.toEnd(app)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertFalse(FirstLaunch.shows(app), "the welcome stays up after the hand-over")
        XCTAssertNotNil(app.surfaces.field, "the chain ends in New Tab's field")
        XCTAssertNil(app.browser.tab, "a phone that has just joined has opened nothing")
        XCTAssertNil(TabStack.of(app).gallery)
    }
}
