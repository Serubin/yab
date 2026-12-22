import AppKit
import Foundation
import Testing
import WebKit
@testable import Fast

/// A popup an extension sets for a tab (`action.setPopup({tabId})`) is kept
/// under that tab, and a peek is a tab in front of its window while it is
/// up. A press over the peek read the entry of the tab under it, so the
/// popup set for the peek was kept and never used.
@MainActor
@Suite(.serialized)
struct ExtensionPeekPopupTests {
    /// A window with a row of tabs and a loaded extension whose manifest
    /// names `popup.html`. Pages are made, not loaded: what a press looks
    /// up needs the tab to belong to the extension's controller, not its page.
    @MainActor
    final class World {
        let folder: URL
        let owner: Extensions
        let context: WKWebExtensionContext
        let browser: Browser
        var row: [Tab] = []
        var peek: Tab?

        init(tabs: Int) async throws {
            try #require(Store.testing)
            _ = NSApplication.shared
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("peek-popup-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #"{"manifest_version":3,"name":"Peek popup","version":"1.0","action":{"default_popup":"popup.html"}}"#
                .write(to: folder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
            for name in ["popup", "under", "other", "peeked", "every"] {
                try "<!doctype html><title>\(name)</title>".write(to: folder.appendingPathComponent("\(name).html"), atomically: true, encoding: .utf8)
            }

            owner = Extensions(signIn: UUID())
            context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
            context.baseURL = try #require(URL(string: "\(Extensions.scheme)://popup\(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""))/"))
            try owner.controller.load(context)
            browser = Browser(windowID: UUID())
            owner.follow(browser)
            row = (0..<tabs).map { _ in tab() }
            browser.lay(row)
            browser.activeID = row[0].id
            owner.browser = browser
        }

        func tab() -> Tab {
            let configuration = Web.configuration(store: owner.store, extensions: false)
            configuration.webExtensionController = owner.controller
            let tab = Tab(configuration: configuration, factory: .webKitOnly)
            browser.prepare(tab)
            requireNativeWebKitFixture(tab, "ExtensionPeekPopupTests").loadHTMLString("<!doctype html><title>page</title>", baseURL: URL(string: "http://127.0.0.1:9/")!)
            return tab
        }

        /// A peek, as LinkPeek presents one: a page outside the row, up over the tab it came from.
        func peekUp() -> Tab {
            let peek = tab()
            self.peek = peek
            browser.outside.append(peek)
            row[0].peek = peek
            browser.peeking = peek
            browser.peekFrom = row[0].id
            return peek
        }

        func peekAway() {
            browser.peeking = nil
            browser.peekFrom = nil
            row[0].peek = nil
            if let peek { browser.outside.removeAll { $0 === peek } }
            peek = nil
        }

        /// What the extension's page asks of Yab for `setPopup`: `tab` is the
        /// one it names, or every tab when nil.
        func set(_ path: String, for tab: Tab?) async throws {
            let index = tab.flatMap { tab in owner.placedTabs.firstIndex { $0 === tab } } ?? -1
            _ = try await ExtensionShims.answer(["api": "action.popup", "args": [path, index]], from: context, owner: owner)
        }

        /// The page a press opens, as `popupURL` finds it.
        func pressed(small: Tab? = nil) -> String? {
            owner.popupURL(for: context, small: small)?.path
        }

        func tearDown() {
            peekAway()
            owner.unfollow(browser)
            browser.letGo()
            try? FileManager.default.removeItem(at: Store.file("session-window-\(browser.windowID!.uuidString).json"))
            try? owner.controller.unload(context)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    @Test func aPressOverAPeekOpensThePopupSetForThePeek() async throws {
        let world = try await World(tabs: 1)
        defer { world.tearDown() }
        let under = world.row[0]

        try await world.set("under.html", for: under)
        let peek = world.peekUp()
        try await world.set("peeked.html", for: peek)
        #expect(world.owner.peekInFront(of: world.browser) === peek)
        #expect(world.pressed() == "/peeked.html")

        // Put away: the tab under it keeps its own popup.
        world.peekAway()
        #expect(world.pressed() == "/under.html")

        // A peek with no popup of its own gets the one set for every tab, not the tab under it.
        try await world.set("every.html", for: nil)
        try await world.set("under.html", for: under)
        _ = world.peekUp()
        #expect(world.pressed() == "/every.html")
        world.peekAway()
        #expect(world.pressed() == "/under.html")
    }

    @Test func aPressWithNoPeekKeepsTheRowsTheSmallWindowsOrEveryTabsPopup() async throws {
        let world = try await World(tabs: 3)
        defer { world.tearDown() }
        let (under, other, bare) = (world.row[0], world.row[1], world.row[2])

        // Nothing set: the manifest's popup.
        #expect(world.pressed() == "/popup.html")
        #expect(world.pressed(small: other) == "/popup.html")

        // The row's active tab has its own entry, and a small window's page its own.
        try await world.set("under.html", for: under)
        try await world.set("other.html", for: other)
        #expect(world.pressed() == "/under.html")
        #expect(world.pressed(small: other) == "/other.html")
        #expect(world.pressed(small: bare) == "/popup.html")

        // One set for every tab covers the tabs with no entry of their own.
        try await world.set("every.html", for: nil)
        #expect(world.pressed() == "/every.html")
        try await world.set("under.html", for: under)
        #expect(world.pressed() == "/under.html")
        #expect(world.pressed(small: bare) == "/every.html")
    }
}
