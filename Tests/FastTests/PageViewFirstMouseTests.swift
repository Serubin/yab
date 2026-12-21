import AppKit
import Testing
import WebKit
@testable import Fast

/// A click on a page in a window that is not in front reaches the page
/// (PageView.acceptsFirstMouse), as one on a tab does.
@MainActor
struct PageViewFirstMouseTests {
    @Test func aPageTakesThePressThatBringsItsWindowForward() throws {
        let window = NSWindow(contentRect: NSRect(x: -30000, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let page = PageView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: WKWebViewConfiguration())
        window.contentView = page
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 300, y: 200), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(!window.isKeyWindow)
        #expect(page.acceptsFirstMouse(for: down))
    }
}
