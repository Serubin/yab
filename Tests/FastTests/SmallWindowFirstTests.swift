import AppKit
import Testing
import WebKit
@testable import Fast

/// In the handoff suite, serialized with it: both stand a shell in for
/// Links.window.
extension LinkWindowHandoffTests {
    @Test func smallWindowFirstRowUsesTheSameNativeSettingAsSettings() throws {
        let previous = Store.settings.object(forKey: LinkWindow.firstKey)
        defer { Store.settings.set(previous, forKey: LinkWindow.firstKey) }
        Store.settings.removeObject(forKey: LinkWindow.firstKey)
        #expect(!LinkWindow.first)
        let item = try #require(SettingsItem.all.first { $0.id == "experimental-small-window-first" })
        #expect(NativeActions.classification(item) == "read_write")
        let setting = try #require(NativeSetting.all.first { $0.id == item.id })
        let prefs = Preferences()
        #expect(setting.read(prefs) == .bool(false))
        try setting.write(prefs, .bool(true))
        #expect(LinkWindow.first && setting.read(prefs) == .bool(true))
        try setting.write(prefs, .bool(false))
        #expect(!LinkWindow.first && setting.read(prefs) == .bool(false))
    }

    @Test func smallWindowIsUpBeforeItsPageIsMadeThenLaysItIn() throws {
        try withShell { browser in
            let tab = browser.blankTab()
            browser.prepare(tab)
            browser.outside.append(tab)
            let url = try #require(URL(string: "http://127.0.0.1:9/small-window-first"))
            tab.expect(url)
            let link = LinkWindow.present(tab, for: browser, pageLater: true)
            defer { close(link) }
            link.window.setFrameOrigin(NSPoint(x: -30000, y: 0))
            #expect(link.window.isVisible)
            #expect(tab.builtPage == nil)
            let holder = try #require(Self.holder(in: link.window.contentView))
            #expect(holder.subviews.count == 1)

            tab.go(to: url)
            holder.attach()
            let page = try #require(tab.builtPage)
            #expect(page.superview === holder)
            #expect(holder.subviews.first === page && holder.subviews.count == 2)
            #expect(page.frame == holder.pageFrame)
            #expect(tab.pullView?.superview === holder)
            #expect(tab.engineSent == url)
            #expect(link.window.firstResponder === page)
            holder.attach()
            #expect(holder.subviews.count == 2)
        }
    }

    @Test(arguments: [false, true])
    func linkFromAnotherAppLoadsInItsSmallWindowEitherWay(first: Bool) throws {
        let previousSetting = Store.settings.object(forKey: LinkWindow.firstKey)
        Store.settings.set(first, forKey: LinkWindow.firstKey)
        defer { Store.settings.set(previousSetting, forKey: LinkWindow.firstKey) }
        try withShell { browser in
            let before = Set(LinkWindow.all.map(ObjectIdentifier.init))
            let url = try #require(URL(string: "http://127.0.0.1:9/small-window-first"))
            LinkWindow.show(url, for: browser)
            let link = try #require(LinkWindow.all.last { !before.contains(ObjectIdentifier($0)) })
            defer { close(link) }
            link.window.setFrameOrigin(NSPoint(x: -30000, y: 0))
            #expect(link.window.isVisible)
            #expect(link.tab.address == url)
            #expect(link.tab.engineSent == url)
            let page = try #require(link.tab.builtPage)
            let holder = try #require(page.superview as? PageHolder)
            #expect(holder.window === link.window)
            #expect(holder.subviews.first === page)
            #expect(link.window.firstResponder === page)
        }
    }

    private func withShell(_ body: (Browser) throws -> Void) throws {
        _ = NSApplication.shared
        let previousWindow = Links.window
        let windowID = UUID()
        let browser = Browser(windowID: windowID)
        let shell = NSWindow(contentRect: NSRect(x: -30000, y: 0, width: 700, height: 500),
                             styleMask: [.titled], backing: .buffered, defer: false)
        shell.isReleasedWhenClosed = false
        shell.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        shell.orderFront(nil)
        Links.window = shell
        defer {
            browser.letGo()
            shell.close()
            shell.contentView = nil
            Links.window = previousWindow
            for space in browser.spaces {
                let suffix = space.id == Space.firstID ? "" : "-\(space.id.uuidString)"
                try? FileManager.default.removeItem(at: Store.file("session-window-\(windowID.uuidString)\(suffix).json"))
            }
        }
        try body(browser)
    }

    private func close(_ link: LinkWindow) {
        link.window.close()
        link.window.contentView = nil
    }

    private static func holder(in view: NSView?) -> PageHolder? {
        guard let view else { return nil }
        if let holder = view as? PageHolder { return holder }
        for child in view.subviews {
            if let found = holder(in: child) { return found }
        }
        return nil
    }
}
