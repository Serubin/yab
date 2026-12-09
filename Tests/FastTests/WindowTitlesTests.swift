import AppKit
import Testing
import WebKit
@testable import Fast

@MainActor @Suite(.serialized)
struct WindowTitlesTests {
    @Test func mainTitleIsNeverEmptyWhileOn() {
        #expect(WindowTitles.main("", on: false) == "")
        #expect(WindowTitles.main("", on: true) == Brand.name)
        #expect(WindowTitles.main("Inbox", on: true) == "Inbox")
        #expect(WindowTitles.main("Inbox", on: false) == "Inbox")
    }

    @Test func smallTitleIsPrefixedOnlyWhileOn() {
        let tab = Tab(later: Store.websites)
        tab.restore(url: URL(string: "https://small-title.test/")!, title: "Guest")
        #expect(WindowTitles.small(tab, on: false) == "")
        #expect(WindowTitles.small(tab, on: true) == "Small: Guest")
        tab.name = ""
        #expect(WindowTitles.small(tab, on: true) == "Small: \(Brand.name)")
    }

    @Test func privateSmallWindowKeepsItsPageUnsaid() {
        let tab = Tab(shy: true, bench: true, factory: .webKitOnly)
        defer { tab.close() }
        tab.restore(url: URL(string: "https://secret.test/")!, title: "Secret")
        #expect(WindowTitles.small(tab, on: true) == "Small: Private Window")
        let orphan = Tab(later: .nonPersistent())
        orphan.restore(url: URL(string: "https://secret.test/popup")!, title: "Secret popup")
        #expect(!orphan.shy)
        #expect(WindowTitles.small(orphan, on: true) == "Small: Private Window")
    }
}

/// In the handoff suite, serialized with it: both stand a shell in for
/// Links.window, and a write of the setting retitles its Small Windows.
extension LinkWindowHandoffTests {
    @Test func windowTitlesRowUsesTheSameNativeSettingAsSettings() throws {
        let previous = Store.settings.object(forKey: WindowTitles.key)
        defer { Store.settings.set(previous, forKey: WindowTitles.key) }
        Store.settings.removeObject(forKey: WindowTitles.key)
        #expect(!WindowTitles.on)
        let item = try #require(SettingsItem.all.first { $0.id == "experimental-window-titles" })
        #expect(NativeActions.classification(item) == "read_write")
        let setting = try #require(NativeSetting.all.first { $0.id == item.id })
        let prefs = Preferences()
        #expect(setting.read(prefs) == .bool(false))
        try setting.write(prefs, .bool(true))
        #expect(WindowTitles.on && setting.read(prefs) == .bool(true))
        try setting.write(prefs, .bool(false))
        #expect(!WindowTitles.on && setting.read(prefs) == .bool(false))
    }

    @Test func smallWindowIsTitledFromItsPageOnlyWhileOn() async throws {
        _ = NSApplication.shared
        let previousSetting = Store.settings.object(forKey: WindowTitles.key)
        Store.settings.set(false, forKey: WindowTitles.key)
        let previousWindow = Links.window
        let windowID = UUID()
        let browser = Browser(windowID: windowID)
        let shell = NSWindow(contentRect: NSRect(x: -30000, y: 0, width: 700, height: 500),
                             styleMask: [.titled], backing: .buffered, defer: false)
        shell.isReleasedWhenClosed = false
        shell.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        shell.orderFront(nil)
        Links.window = shell
        var mini: LinkWindow?
        defer {
            mini?.window.close()
            mini?.window.contentView = nil
            browser.letGo()
            shell.close()
            shell.contentView = nil
            Links.window = previousWindow
            Store.settings.set(previousSetting, forKey: WindowTitles.key)
            for space in browser.spaces {
                let suffix = space.id == Space.firstID ? "" : "-\(space.id.uuidString)"
                try? FileManager.default.removeItem(at: Store.file("session-window-\(windowID.uuidString)\(suffix).json"))
            }
        }

        let tab = browser.blankTab()
        browser.prepare(tab)
        browser.outside.append(tab)
        let page = tab.page
        LinkWindow.present(tab, for: browser)
        let link = try #require(LinkWindow.owning(page: page))
        mini = link
        link.window.setFrameOrigin(NSPoint(x: -30000, y: 0))
        #expect(link.window.title == "")

        Store.settings.set(true, forKey: WindowTitles.key)
        WindowTitles.changed()
        #expect(link.window.title == "Small: \(tab.label)")

        tab.name = "Renamed"
        // ObservationLoop reads a change a main run-loop turn after it.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))
        #expect(link.window.title == "Small: Renamed")

        Store.settings.set(false, forKey: WindowTitles.key)
        WindowTitles.changed()
        #expect(link.window.title == "")
    }
}
