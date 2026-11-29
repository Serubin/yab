import AppKit
import Testing
import WebKit
@testable import Fast

/// While a peek is over a page, extensions must be told the peek is the tab
/// in front: a password manager matches logins against that tab's address.
@MainActor
@Suite(.serialized)
struct PeekExtensionIdentityTests {
    @MainActor private final class Scene {
        let folder: URL
        let signIn = UUID()
        let owner: Extensions
        let context: WKWebExtensionContext
        let browser = Browser(windowID: UUID())
        let window: NSWindow
        let view = PeekView()
        private(set) var opener: Fast.Tab!
        private(set) var probe: WKWebView!

        static func page(_ name: String) -> URL { URL(string: "http://127.0.0.1:9/\(name)")! }

        init() async throws {
            try #require(Store.testing)
            _ = NSApplication.shared
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("peek-identity-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #"{"manifest_version":3,"name":"Peek identity","version":"1.0","permissions":["tabs"],"host_permissions":["http://127.0.0.1/*"]}"#
                .write(to: folder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
            try "<!doctype html><title>probe</title>".write(to: folder.appendingPathComponent("probe.html"), atomically: true, encoding: .utf8)
            owner = Extensions(signIn: signIn)
            context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
            context.baseURL = try #require(URL(string: "\(Extensions.scheme)://peek\(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""))/"))
            context.setPermissionStatus(.grantedExplicitly, for: .tabs)
            context.setPermissionStatus(.grantedExplicitly, for: try WKWebExtension.MatchPattern(string: "http://127.0.0.1/*"))
            try owner.controller.load(context)

            window = NSWindow(contentRect: NSRect(x: -30000, y: 0, width: 700, height: 500),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            view.browser = browser
            browser.peekView = view
            owner.follow(browser)
            owner.browser = browser

            opener = tab("opener")
            browser.lay([opener])
            browser.activeID = opener.id
            let nativeWindow = try #require(owner.window(of: opener))
            owner.controller.didFocusWindow(nativeWindow)

            probe = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240),
                              configuration: try #require(context.webViewConfiguration))
            probe.load(URLRequest(url: context.baseURL.appendingPathComponent("probe.html")))
            let ready = try await Loaded.until(10) {
                let up = (try? await probe.evaluateJavaScript("location.pathname === '/probe.html' && document.readyState === 'complete' && !!chrome.tabs")) as? Bool == true
                return up && owner.told(opener) == browser.windowID && !opener.loading && opener.address == Self.page("opener")
            }
            try #require(ready)
            _ = try await probe.evaluateJavaScript("window.activations = []; chrome.tabs.onActivated.addListener(i => window.activations.push(i.tabId)); true")
        }

        /// A page of this sign-in's, loaded without a server.
        func tab(_ name: String) -> Fast.Tab {
            let configuration = Web.configuration(store: owner.store, extensions: false)
            configuration.webExtensionController = owner.controller
            let tab = Fast.Tab(configuration: configuration, factory: .webKitOnly)
            browser.prepare(tab)
            requireNativeWebKitFixture(tab, "PeekExtensionIdentityTests")
                .loadHTMLString("<!doctype html><title>\(name)</title>", baseURL: Self.page(name))
            return tab
        }

        /// As `peek(_:from:)` puts one up, over a page of this sign-in's.
        @discardableResult
        func peek(_ page: Fast.Tab) async throws -> Fast.Tab {
            browser.dropPeek(of: opener)
            page.from = opener.id
            browser.outside.append(page)
            // `outside` tells only the listed sign-ins, which this owner isn't.
            owner.rowChanged()
            opener.peek = page
            browser.peeking = page
            browser.peekFrom = opener.id
            view.present(page, shy: false, from: opener.builtPage)
            return page
        }

        func loadedPeek(_ name: String = "peeked") async throws -> Fast.Tab {
            let page = try await peek(tab(name))
            try await settle(page, name)
            return page
        }

        func settle(_ page: Fast.Tab, _ name: String) async throws {
            let told = try await Loaded.until(10) {
                owner.told(page) == browser.windowID && !page.loading && page.address == Self.page(name)
            }
            try #require(told)
        }

        var nativeWindow: ExtensionWindow { owner.window(of: opener)! }

        var front: ExtensionTab? { nativeWindow.activeTab(for: context) as? ExtensionTab }

        var listed: [Fast.Tab] { nativeWindow.tabs(for: context).compactMap { ($0 as? ExtensionTab)?.tab } }

        func selected(_ tab: Fast.Tab) -> Bool { owner.adapter(for: tab).isSelected(for: context) }

        func call(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
            try await probe.callAsyncJavaScript(body, arguments: arguments, contentWorld: .page)
        }

        func queriedActive() async throws -> [String] {
            try #require(try await call("return (await chrome.tabs.query({active: true, currentWindow: true})).map(t => t.url)") as? [String])
        }

        func nativeID(_ name: String) async throws -> Int {
            try #require(try await call("return (await chrome.tabs.query({})).find(t => t.url === url)?.id",
                                        ["url": Self.page(name).absoluteString]) as? Int)
        }

        func isActive(_ id: Int) async throws -> Bool {
            let value = try await call("return (await chrome.tabs.get(id)).active", ["id": id])
            return try #require(value as? Bool)
        }

        func activated(_ id: Int) async throws -> Bool {
            try await Loaded.until(5) {
                (try await call("return window.activations.at(-1) === id", ["id": id])) as? Bool == true
            }
        }

        /// Waits for a page to leave `outside`, telling this owner as `outside` would.
        func gone(_ page: Fast.Tab) async throws -> Bool {
            try await Loaded.until(5) {
                guard !browser.outside.contains(where: { $0 === page }) else { return false }
                owner.rowChanged()
                return owner.told(page) == nil
            }
        }

        func forgetActivations() async throws { _ = try await call("window.activations = []") }

        func end() {
            probe?.stopLoading()
            browser.hidePeek()
            owner.unfollow(browser)
            browser.letGo()
            browser.dozing?.invalidate()
            browser.stuck.timer?.invalidate()
            browser.pressure?.cancel()
            window.close()
            window.contentView = nil
            try? owner.controller.unload(context)
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: Store.file("session-window-\(browser.windowID!.uuidString).json"))
        }
    }

    private func expectOpenerInFront(_ scene: Scene) async throws {
        #expect(scene.front?.tab === scene.opener)
        #expect(scene.selected(scene.opener))
        #expect(try await scene.queriedActive() == [Scene.page("opener").absoluteString])
    }

    @Test func aPeekOnScreenIsTheTabInFront() async throws {
        let scene = try await Scene()
        defer { scene.end() }
        let openerID = try await scene.nativeID("opener")
        let page = try await scene.loadedPeek()
        let adapter = scene.owner.adapter(for: page)

        #expect(scene.front === adapter)
        #expect(scene.front?.url(for: scene.context) == Scene.page("peeked"))
        #expect(scene.owner.activeAdapter(in: scene.browser)?.tab !== scene.opener)
        #expect(scene.selected(page))
        #expect(!scene.selected(scene.opener))
        #expect(scene.listed.map(\.id) == [scene.opener.id, page.id])
        #expect(adapter.indexInWindow(for: scene.context) == 1)

        #expect(try await scene.queriedActive() == [Scene.page("peeked").absoluteString])
        let peekID = try await scene.nativeID("peeked")
        #expect(peekID != openerID)
        #expect(try await scene.isActive(peekID))
        #expect(!(try await scene.isActive(openerID)))
        #expect(try await scene.activated(peekID))

        // Switched away from: put by, out of the list, the opener in front.
        try await scene.forgetActivations()
        scene.browser.hidePeek()
        try await expectOpenerInFront(scene)
        #expect(scene.listed.map(\.id) == [scene.opener.id])
        #expect(!scene.selected(page))
        #expect(try await scene.activated(openerID))

        // And back with its tab.
        try await scene.forgetActivations()
        scene.browser.followPeek()
        #expect(scene.front === adapter)
        #expect(try await scene.queriedActive() == [Scene.page("peeked").absoluteString])
        #expect(try await scene.activated(peekID))

        try await scene.forgetActivations()
        scene.browser.closePeek()
        try await expectOpenerInFront(scene)
        #expect(try await scene.gone(page))
        #expect(scene.listed.map(\.id) == [scene.opener.id])
        #expect(try await scene.activated(openerID))
    }

    @Test func aKeptPeekStaysTheSameTab() async throws {
        let scene = try await Scene()
        defer { scene.end() }
        let page = try await scene.loadedPeek()
        let adapter = scene.owner.adapter(for: page)
        let before = try await scene.queriedActive()
        #expect(before == [Scene.page("peeked").absoluteString])
        let peekID = try await scene.nativeID("peeked")

        scene.browser.keepPeek()
        #expect(try await Loaded.until(10) { scene.browser.activeID == page.id })
        #expect(scene.front === adapter)
        #expect(!scene.selected(scene.opener))
        #expect(scene.listed.map(\.id) == [scene.opener.id, page.id])
        #expect(try await scene.nativeID("peeked") == peekID)
        #expect(try await scene.isActive(peekID))
        #expect(try await scene.activated(peekID))
    }

    @Test func aNewPeekReplacesTheOld() async throws {
        let scene = try await Scene()
        defer { scene.end() }
        _ = try await scene.loadedPeek("first")
        let second = try await scene.loadedPeek("second")
        #expect(scene.front?.tab === second)
        #expect(scene.listed.map(\.id) == [scene.opener.id, second.id])
        #expect(try await scene.queriedActive() == [Scene.page("second").absoluteString])
    }

    @Test func anExtensionCanBringForwardAndCloseAPeek() async throws {
        let scene = try await Scene()
        defer { scene.end() }
        let page = try await scene.loadedPeek()
        _ = try await scene.queriedActive()
        let peekID = try await scene.nativeID("peeked")

        scene.browser.hidePeek()
        _ = try await scene.call("await chrome.tabs.update(id, {active: true})", ["id": peekID])
        #expect(try await Loaded.until(5) { scene.browser.peeking === page })
        #expect(scene.front?.tab === page)

        _ = try await scene.call("await chrome.tabs.remove(id)", ["id": peekID])
        #expect(try await scene.gone(page))
        #expect(scene.opener.peek == nil)
        try await expectOpenerInFront(scene)
    }

    @Test func aPeekExtensionsMayNotSeeLeavesNoTabInFront() async throws {
        let scene = try await Scene()
        defer { scene.end() }
        // Private, with no controller: another sign-in to this owner.
        let hidden = Fast.Tab(shy: true, configuration: Web.configuration(shy: true, store: .nonPersistent()), factory: .webKitOnly)
        scene.browser.prepare(hidden)
        try #require(!scene.owner.seen(hidden))
        try await scene.peek(hidden)
        #expect(scene.front == nil)
        #expect(scene.owner.activeAdapter(in: scene.browser) == nil)
        #expect(!scene.selected(scene.opener))
        #expect(try await scene.queriedActive().isEmpty)
        scene.browser.closePeek()
        try await expectOpenerInFront(scene)
    }

    @Test func aRowTabPeekedLiveIsInFrontAndListedOnce() async throws {
        let scene = try await Scene()
        defer { scene.end() }
        let other = scene.tab("live")
        scene.browser.lay([scene.opener, other])
        try await scene.settle(other, "live")
        scene.browser.peekLive(other)
        try #require(scene.browser.peeking === other)
        #expect(scene.front?.tab === other)
        #expect(!scene.selected(scene.opener))
        #expect(scene.listed.map(\.id) == [scene.opener.id, other.id])
        #expect(try await scene.queriedActive() == [Scene.page("live").absoluteString])
        scene.browser.closePeek()
        try await expectOpenerInFront(scene)
        #expect(scene.listed.map(\.id) == [scene.opener.id, other.id])
    }
}
