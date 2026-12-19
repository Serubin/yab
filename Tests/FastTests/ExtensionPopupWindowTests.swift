import AppKit
import Foundation
import Testing
import WebKit
@testable import Fast

/// With two windows up, an extension's popup opens in the one in front, not
/// in whichever got the extension's button last.
@MainActor
@Suite(.serialized, .extensionPopupAlone, .enabled("no test screen; the built-in one is off-limits") { await TestScreen.available })
struct ExtensionPopupWindowTests {
    /// An extension with a popup.
    @MainActor
    final class World {
        let folder: URL
        let owner = Extensions.shared
        let context: WKWebExtensionContext

        init() async throws {
            try #require(Store.testing)
            _ = NSApplication.shared
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("popup-window-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #"{"manifest_version":3,"name":"Popup window","version":"1.0","action":{"default_popup":"popup.html"}}"#
                .write(to: folder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
            try "<!doctype html><title>popup</title><body>popup</body>"
                .write(to: folder.appendingPathComponent("popup.html"), atomically: true, encoding: .utf8)
            context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
            context.baseURL = try #require(URL(string: "\(Extensions.scheme)://popup\(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""))/"))
            try owner.controller.load(context)
        }

        /// Puts up two browser windows with the extension's button in each,
        /// the second's the newer, and runs `body` with them once they are
        /// arranged. The popup and the windows are gone after.
        func withTwoWindows(_ arrange: (_ first: NSWindow, _ second: NSWindow) -> Void,
                            _ body: (_ first: NSWindow, _ second: NSWindow) async throws -> Void) async throws {
            try #require(try await Loaded.until(30) { !ExtensionPopup.shared.isShown })
            // The popup is this suite's while it runs; the list of windows is still every suite's.
            var browsers: [Browser] = []
            var windows: [NSWindow] = []
            defer {
                ExtensionPopup.shared.close()
                for window in windows {
                    window.contentView?.subviews.forEach { $0.removeFromSuperview() }
                    window.close()
                }
                for browser in browsers {
                    BrowserWindows.shared.forgetForTests(browser)
                    Extensions.all.forEach { $0.unfollow(browser) }
                    browser.letGo()
                    try? FileManager.default.removeItem(at: Store.file("session-window-\(browser.windowID!.uuidString).json"))
                }
            }
            for offset in [0.0, 60.0] {
                let browser = Browser(windowID: UUID())
                let window = try Self.window(offset: offset)
                browsers.append(browser)
                windows.append(window)
                BrowserWindows.shared.register(window, for: browser)
                window.orderFrontRegardless()
                let button = AnchorView(id: context.uniqueIdentifier, edge: .maxY)
                button.frame = NSRect(x: 20, y: 20, width: 28, height: 28)
                try #require(window.contentView).addSubview(button)
            }
            let (first, second) = (windows[0], windows[1])
            arrange(first, second)
            try await body(first, second)
        }

        /// The popup, once it is on screen: its web view has left the hidden
        /// stage in the window's content for the popover's own window.
        func revealed(from first: NSWindow) async throws -> NSWindow {
            let up = try await Loaded.until(15) { ExtensionPopup.shared.isRevealed && ExtensionPopup.shared.view?.window !== first }
            try #require(up, "the popup never appeared")
            return try #require(ExtensionPopup.shared.view?.window)
        }

        /// Has the extension call action.openPopup() and expects the popup
        /// in the first window, on the stage and then on screen.
        func expectPopupInTheFirstWindow(_ arrange: (_ first: NSWindow, _ second: NSWindow) -> Void) async throws {
            let action = try #require(context.action(for: nil))
            try await withTwoWindows(arrange) { first, second in
                try await owner.webExtensionController(owner.controller, presentActionPopup: action, for: context)
                let staged = ExtensionPopup.shared.view?.window.flatMap(Extensions.home)
                #expect(staged === first, "staged in window \(staged?.windowNumber ?? 0), expected \(first.windowNumber), the other \(second.windowNumber)")
                let shown = try await revealed(from: first)
                let home = Extensions.home(of: shown)
                #expect(home === first, "shown in window \(home?.windowNumber ?? 0), expected \(first.windowNumber), the other \(second.windowNumber)")
            }
        }

        /// Puts `window` in front as the browser knows it. The test process
        /// is not the active app, so no window can become key: the notification
        /// is what a window becoming key says.
        static func bringToFront(_ window: NSWindow) {
            window.orderFrontRegardless()
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        }

        static func window(offset: CGFloat) throws -> NSWindow {
            let screen = try #require(TestScreen.screen).visibleFrame
            let window = NSWindow(contentRect: NSRect(x: screen.minX + 80 + offset, y: screen.minY + 80 + offset, width: 500, height: 360),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }

        func tearDown() {
            try? owner.controller.unload(context)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// A popup keeps reporting the window it opened in when another comes to
    /// the front, so "the current window" from it, and its tab, stay the
    /// one that was clicked.
    @Test func aPopupKeepsReportingItsOwnWindow() async throws {
        let world = try await World()
        defer { world.tearDown() }
        let action = try #require(world.context.action(for: nil))
        try await world.withTwoWindows({ first, _ in World.bringToFront(first) }) { first, second in
            try await world.owner.webExtensionController(world.owner.controller, presentActionPopup: action, for: world.context)
            _ = try await world.revealed(from: first)
            let expected = try #require(world.owner.extensionWindow(for: first))
            #expect(ExtensionPopup.shared.pageWindow(for: world.context) === expected)
            World.bringToFront(second)
            try #require(world.owner.window === world.owner.extensionWindow(for: second), "the other window is in front now")
            #expect(ExtensionPopup.shared.pageWindow(for: world.context) === expected, "the popup follows the window in front")
        }
    }

    /// A sleeping extension pressed in one window and loaded after another
    /// took the focus opens in the window pressed, and reports it.
    @Test func aDelayedPressActsOnTheWindowPressed() async throws {
        let world = try await World()
        defer { world.tearDown() }
        try await world.withTwoWindows({ first, _ in World.bringToFront(first) }) { first, second in
            defer { world.owner.forgetLoadedForTests(world.context) }
            await world.owner.pressAsleepForTests(world.context, in: first) {
                World.bringToFront(second)
            }
            try #require(world.owner.window === world.owner.extensionWindow(for: second), "the other window is in front now")
            let shown = try await world.revealed(from: first)
            #expect(Extensions.home(of: shown) === first)
            #expect(ExtensionPopup.shared.place.home === first)
            #expect(ExtensionPopup.shared.pageWindow(for: world.context) === world.owner.extensionWindow(for: first))
        }
    }

    /// The newer window is hidden and Settings has the keys: the popup opens
    /// in the window still on screen.
    @Test func aPopupDoesNotOpenInAHiddenWindow() async throws {
        let world = try await World()
        defer { world.tearDown() }
        let settings = try World.window(offset: 120)
        defer { settings.close() }
        try await world.expectPopupInTheFirstWindow { first, second in
            second.orderOut(nil)
            first.orderFrontRegardless()
            settings.makeKeyAndOrderFront(nil)
        }
    }

    /// Both windows are on screen: the popup opens in the one in front, though
    /// the other got its button later.
    @Test func aPopupOpensInTheWindowInFront() async throws {
        let world = try await World()
        defer { world.tearDown() }
        try await world.expectPopupInTheFirstWindow { first, _ in World.bringToFront(first) }
    }
}
