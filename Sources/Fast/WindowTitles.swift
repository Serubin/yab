import AppKit

// Window titles for window tools (AutoRaise, AltTab), an experiment (Settings ›
// Experimental): they skip a window whose title is empty.

enum WindowTitles {
    static let key = "experimental.windowTitles"
    static let smallPrefix = "Small: "
    static var on: Bool { Store.settings.bool(forKey: key) }

    /// A browser window's title, never empty while on.
    static func main(_ title: String, on: Bool = on) -> String {
        on && title.isEmpty ? Brand.name : title
    }

    /// A Small Window's title: empty while off, as AppKit leaves it.
    @MainActor static func small(_ tab: Tab, on: Bool = on) -> String {
        guard on else { return "" }
        // A private window's popup can lose its opener and so its `shy`, never its store.
        let label = tab.shy || !tab.pageStore.isPersistent ? "Private Window" : tab.label
        return smallPrefix + (label.isEmpty ? Brand.name : label)
    }

    /// Every open window titled again, after the switch changed.
    @MainActor static func changed() {
        BrowserWindows.shared.retitleAll()
        LinkWindow.all.forEach { $0.followTitle() }
    }
}
