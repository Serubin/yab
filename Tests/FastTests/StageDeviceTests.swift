import AppKit
import Testing
@testable import Fast

/// Device mode belongs to one tab. A switch shows a Chromium page on the
/// stage ahead of SwiftUI (`StageView.earlyChromium`), while the stage still
/// had the device of the tab left behind, and the page took it for good
/// (yab#1371).
@MainActor
@Suite(.serialized)
struct StageDeviceTests {
    @Test func theTabSwitchedToKeepsItsOwnSize() throws {
        _ = NSApplication.shared
        let factory = PageEngineFactory(kinds: [.chromium]) { tab, _ in ChromiumPage(tab: tab) }
        let left = Tab(shy: true, engine: .chromium, factory: factory), coming = Tab(shy: true, engine: .chromium, factory: factory)
        let phone = try #require(left.page as? ChromiumPage), page = try #require(coming.page as? ChromiumPage)
        let stage = StageView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 900, height: 700),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = stage
        defer {
            stage.show(nil)
            for page in [phone, page] { page.retire(call: false, pictureInPicture: false) }
            left.close(); coming.close()
            window.contentView = nil
            window.close()
        }
        left.device = DeviceMode(name: DeviceMode.responsive, width: 400, height: 600)
        stage.device = left.device
        stage.show(phone, of: left.id, tab: left)
        window.layoutIfNeeded()
        try #require(phone.emulated?.first == 400)

        stage.show(page, of: coming.id, tab: coming)
        window.layoutIfNeeded()
        #expect(page.emulated == nil)
        #expect(page.frame.width == 900)

        // Back to it, it is the device still.
        stage.show(phone, of: left.id, tab: left)
        window.layoutIfNeeded()
        #expect(phone.emulated?.first == 400 && stage.device == left.device)
    }
}
