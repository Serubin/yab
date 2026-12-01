// Which window and which button an extension's popup hangs from, as values.

enum ExtensionAnchorChoice {
    struct Candidate: Equatable {
        /// The extension's, or the sliders' for a door.
        let id: String
        let window: Int
        let visible: Bool
        let arrived: Double
        let isDoor: Bool
    }

    /// A browser window or a small window.
    struct Home: Equatable {
        let number: Int
        /// On screen: visible, not in the Dock, on the Space in front.
        let usable: Bool
        let isSmall: Bool
        let isInFront: Bool
    }

    /// The newest button of its own in `window`, else the sliders there. Never another window's.
    static func anchor(for id: String, in window: Int, among candidates: [Candidate]) -> Candidate? {
        let here = candidates.filter { $0.window == window && $0.visible }
        let newest: ([Candidate]) -> Candidate? = { $0.max { $0.arrived < $1.arrived } }
        return newest(here.filter { $0.id == id }) ?? newest(here.filter(\.isDoor))
    }

    /// The clicked window, else the key window's, else the one in front. `homes` run front to back.
    static func targetWindow(event: Int?, keyChain: [Int], homes: [Home]) -> Int? {
        if let event { return event }
        if let key = keyChain.first(where: { number in homes.contains { $0.number == number } }) { return key }
        // A small window left behind is not where an extension's popup goes.
        return homes.first { $0.usable && (!$0.isSmall || $0.isInFront) }?.number
    }
}
