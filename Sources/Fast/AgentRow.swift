import AppKit
import SwiftUI
import YabStore

// Agents in One Row (Settings › Agents): the tabs a routine's run or
// an agent from the terminal (Claude Code, Codex through `yab mcp`) opens
// for itself aren't drawn among yours. One row over the column's foot
// stands for them: the agent's name while one works ("3 agents" while
// several do), the tab itself with the hand when one needs you, and the
// tab on its plate while you are on one of theirs. Nothing there while
// none works. Resting on it, the row itself becomes the list of their tabs,
// what asks first, then what works, then the rest under a line; a click
// keeps the list up and gives it the keys. Your own tasks (⌘T, ⌘J, a chat)
// keep their folders.
// docs/agent-row.md.

@MainActor
enum AgentRow {
    // A new key: the old experimental one kept a false for everyone who
    // tried it and turned it back off, and the row is now on for all.
    static let key = "agents.row"

    /// Read where no preferences reach (Folders works out every window's
    /// rows): a defaults read, as cheap as a dictionary's.
    static var on: Bool { Store.settings.object(forKey: key) as? Bool ?? true }

    /// A tab the row stands for: one an agent opened for itself, for a
    /// routine's run or an agent from the terminal, and not since kept,
    /// pinned or put in a folder of yours. A tab of yours the agent was let
    /// into (TabReuse) stays yours, where it is.
    static func holds(_ tab: Tab) -> Bool {
        guard on, tab.bench, tab.pin == nil, !tab.kept, tab.nest == nil, let id = tab.agent else { return false }
        return rowed(Agents.shared.session(Agents.shared.root(of: id)))
    }

    /// Whose tabs go behind the row: a routine's run, an agent that came on
    /// its own, and a task Yab runs that nobody began in Yab: `yab "…"`
    /// from a terminal or a script (a voice agent checking Telegram, 2026-10-19),
    /// or one an outside agent handed over through MCP. Not Yab's own work
    /// out of sight (sealed, its shut folder), not a script.
    static func rowed(_ session: Agents.Session?) -> Bool {
        guard let session, !session.sealed, !session.script, session.parent == nil else { return false }
        return session.routine != nil || session.agent == .external || session.providerBackground || session.person != "app"
    }

    /// What the row says now; nil, no row.
    enum Shown: Equatable {
        /// You are on one of their tabs: the row is that tab.
        case front(Tab)
        /// One tab waits on you.
        case asks(Tab)
        /// Several do: how many, and the first, for its hand.
        case many(Int, Tab)
        /// At work, none asking: the one's name, or how many.
        case working(String)

        var id: String {
            switch self {
            case .front(let tab): return "front " + tab.id.uuidString
            case .asks(let tab): return "asks " + tab.id.uuidString
            case .many(let count, _): return "many \(count)"
            case .working(let words): return "working " + words
            }
        }

        static func == (a: Shown, b: Shown) -> Bool { a.id == b.id }
    }

    /// One agent behind the row, its tabs in the order they stand.
    struct Worker {
        let session: Agents.Session
        let tabs: [Tab]
        /// Working, not done and not resting after its last call.
        var busy: Bool { session.state.live && !session.resting }
        var name: String { session.title ?? session.name }
        var words: String {
            if session.resting { return "Resting" }
            if !session.state.live { return session.state == .failed ? "Couldn’t finish" : "Done" }
            if let progress = session.progress, !progress.isEmpty { return progress }
            return session.now.isEmpty ? "" : AgentDock.say(session.now, name: session.name)
        }
    }

    /// Every agent behind the row in this window: those with tabs held, and
    /// a routine's run at work that has opened none yet. The ones at work
    /// first, then by when they began.
    static func workers(in browser: Browser) -> [Worker] {
        guard on else { return [] }
        let agents = Agents.shared
        var order: [String] = []
        var tabs: [String: [Tab]] = [:]
        for tab in browser.tabs where holds(tab) {
            guard let root = agents.root(of: tab.agent) else { continue }
            if tabs[root] == nil { order.append(root) }
            tabs[root, default: []].append(tab)
        }
        for session in agents.sessions where rowed(session) && session.routine != nil && session.state.live && tabs[session.id] == nil {
            order.append(session.id)
            tabs[session.id] = []
        }
        let found = order.compactMap { id in agents.session(id).map { Worker(session: $0, tabs: tabs[id] ?? []) } }
        return found.filter(\.busy) + found.filter { !$0.busy }
    }

    /// The row's words for what it shows.
    static func words(_ shown: Shown) -> String {
        switch shown {
        case .front(let tab), .asks(let tab): return tab.label
        case .many(let count, _): return "\(count) need you"
        case .working(let words): return words
        }
    }

    static func shown(in browser: Browser) -> Shown? {
        guard on, !browser.inMail else { return nil }
        if let active = browser.active, holds(active) { return .front(active) }
        let held = browser.tabs.filter(holds)
        let asking = held.filter { $0.handoff != nil }
        if asking.count == 1, let tab = asking.first { return .asks(tab) }
        if let first = asking.first { return .many(asking.count, first) }
        let busy = workers(in: browser).filter(\.busy)
        switch busy.count {
        case 0: return nil
        case 1: return .working(busy[0].name)
        default: return .working("\(busy.count) agents")
        }
    }
}

/// The row over the column's foot (Side), as tall as a tab's, with the
/// ground a pin has at rest so it reads as a place and not one of your
/// tabs. Its face holds still: only the hand moves, when one asks.
struct AgentRowView: View {
    @ObservedObject var browser: Browser
    @ObservedObject private var agents = Agents.shared
    @State private var hovering = false
    @ObservedObject private var panel = AgentRowPanel.Model.shared
    /// The panel is up over this window's row (one window's at a time).
    private var open: Bool { panel.up == ObjectIdentifier(browser) }
    private var openBinding: Binding<Bool> {
        Binding(get: { open }, set: { panel.up = $0 ? ObjectIdentifier(browser) : nil })
    }
    /// A click anywhere but on the panel or the row puts the panel away.
    @State private var away: ClickAway?
    @Environment(\.tone) private var tone
    @Environment(\.tabTitleSize) private var titleSize
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        let shown = AgentRow.shown(in: browser)
        VStack(spacing: 0) {
            if let shown {
                Button { show() } label: { label(shown) }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { on in
                        hovering = on
                        panel.pointer(onRow: on, of: browser, inside: inside)
                    }
                    .background { if let away { ClickZone(away: away) } }
                    .padding(.bottom, SideBar.gap)
                    .transition(.opacity)
                    .accessibilityLabel(tip(shown))
                    // The list stands in its place.
                    .opacity(open ? 0 : 1)
            }
        }
        .padding(.horizontal, SideBar.margin)
        .modifier(HoardHush(hoard: browser.hoard))
        // The row grown into the list, from its own place up over the tabs:
        // it takes no room of its own.
        .overlay(alignment: .bottom) {
            if open, shown != nil {
                AgentRowPanel(browser: browser, open: openBinding, away: away)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(still ? .opacity : .modifier(active: AgentRowGrowth(grown: 0), identity: AgentRowGrowth(grown: 1)))
                    .padding(.horizontal, SideBar.margin)
                    .padding(.bottom, SideBar.gap)
            }
        }
        .animation(still ? nil : .easeOut(duration: 0.15), value: shown?.id)
        .animation(still ? nil : .easeOut(duration: 0.16), value: open)
        .onAppear { if away == nil { away = ClickAway { AgentRowPanel.Model.shared.up = nil } } }
        .onChange(of: open) { _, up in away?.watch(up) }
        // The row gone, its panel goes with it, not back with the next one.
        .onChange(of: shown == nil) { _, gone in if gone, open { panel.up = nil } }
        .onDisappear { if open { panel.up = nil }; away?.watch(false) }
    }

    private func label(_ shown: AgentRow.Shown) -> some View {
        HStack(spacing: SideBar.markGap) {
            lead(shown)
                .frame(width: SideBar.mark, height: SideBar.mark)
            Text(words(shown))
                .font(.system(size: titleSize))
                .foregroundStyle(front(shown) || hovering || open ? Palette.strong(on: tone) : Palette.muted(on: tone))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            end(shown)
        }
        .padding(.leading, SideBar.inner)
        .padding(.trailing, SideBar.endInset) // design: a tab row's own ends, its face where a tab's cross is
        .frame(height: SideBar.row)
        .contentShape(RoundedRectangle(cornerRadius: SideBar.radius, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: SideBar.radius, style: .continuous)
                .fill(front(shown) || open ? Palette.wash(on: tone) : Palette.resting(on: tone, hovering: hovering))
        )
    }

    @ViewBuilder private func lead(_ shown: AgentRow.Shown) -> some View {
        switch shown {
        case .front(let tab), .asks(let tab):
            Mark(icon: tab.displayIcon, letter: tab.monogram, size: SideBar.mark)
        case .many(_, let tab):
            AgentFace(tab: tab, size: SideBar.mark, tint: Palette.strong(on: tone), tip: false)
        case .working:
            StillFace(pose: .watch, size: SideBar.mark, tint: Palette.muted(on: tone))
        }
    }

    @ViewBuilder private func end(_ shown: AgentRow.Shown) -> some View {
        switch shown {
        case .front(let tab):
            if tab.worker != nil || tab.handoff != nil {
                AgentFace(tab: tab, size: 15, tint: Palette.strong(on: tone), tip: false)
            }
        case .asks(let tab):
            AgentFace(tab: tab, size: 15, tint: Palette.strong(on: tone), tip: false)
        case .many, .working:
            EmptyView()
        }
    }

    private func front(_ shown: AgentRow.Shown) -> Bool {
        if case .front = shown { return true }
        return false
    }

    private func words(_ shown: AgentRow.Shown) -> String { AgentRow.words(shown) }

    private func tip(_ shown: AgentRow.Shown) -> String {
        switch shown {
        case .asks(let tab), .front(let tab):
            let name = agents.session(agents.root(of: tab.agent)).map { $0.title ?? $0.name } ?? ""
            if let ask = tab.handoff { return name.isEmpty ? ask : "\(name) needs you · \(ask)" }
            return name
        case .many(let count, _): return "\(count) agents need you"
        case .working: return "Agents at work"
        }
    }

    /// A click brings the list at once and keeps it up, with the keys.
    private func show() {
        if !open { panel.reset() }
        panel.held = true
        panel.up = ObjectIdentifier(browser)
    }

    /// Whether the pointer is on the row or its panel now, or between them.
    private func inside() -> Bool { away?.holds(NSEvent.mouseLocation, slack: 5) == true }
}

/// The row's list, in the row's own place and with its corners: the agents'
/// tabs themselves, what asks first, then what works, then under a line the
/// rest newest first, one line for a site's several done tabs. Brought by the
/// pointer alone it leaves the keys with the page; clicked, ↑↓ walk, Return
/// opens, Escape goes. A right click on a line has a tab's own menu.
struct AgentRowPanel: View {
    @ObservedObject var browser: Browser
    @Binding var open: Bool
    @ObservedObject private var model = Model.shared
    @ObservedObject private var agents = Agents.shared
    let away: ClickAway?
    @FocusState private var typing: Bool
    @State private var hovered: String?
    @Environment(\.accessibilityReduceMotion) private var still

    static let row: CGFloat = 46
    /// The lines' inset from its edge, and the line over the finished ones.
    static let inset: CGFloat = 4
    static let seam: CGFloat = 9
    /// Its corners are the row's, a line's lit ground concentric with them.
    private static var corner: CGFloat { SideBar.radius }

    @MainActor
    final class Model: ObservableObject {
        static let shared = Model()
        @Published var chosen = 0
        /// The window whose row it is up over, if any.
        @Published var up: ObjectIdentifier? {
            didSet {
                if up == nil { held = false; due?.cancel(); due = nil }
                else if up != oldValue { since = ProcessInfo.processInfo.systemUptime }
            }
        }
        /// It comes up under the pointer, its bottom line where the row was:
        /// a click meant for the row must not open or close that tab.
        private var since: TimeInterval = 0
        var fresh: Bool { ProcessInfo.processInfo.systemUptime - since < 0.3 }
        /// Clicked, not only pointed at: it stays until a click elsewhere,
        /// Escape or a pick, and has the keys.
        @Published var held = false
        func reset() { chosen = 0; held = false }

        /// The pointer rests this long on the row before the panel comes, so
        /// crossing it on the way to the foot brings nothing; and is this
        /// long off both before it goes.
        static let rest: TimeInterval = 0.12
        static let leave: TimeInterval = 0.25
        private var due: DispatchWorkItem?
        private var inside: (() -> Bool)?
        /// Hears the pointer go (AgentRowExit).
        fileprivate weak var exit: AgentRowExit.Area?

        func pointer(onRow on: Bool, of browser: Browser, inside: @escaping () -> Bool) {
            self.inside = inside
            guard on else { return left() }
            let id = ObjectIdentifier(browser)
            if up == id { due?.cancel(); due = nil; return }
            // A tab carried across the row isn't a look at it.
            after(Self.rest) { [weak self] in
                guard let self, inside(), NSEvent.pressedMouseButtons == 0 else { return }
                reset()
                up = id
            }
        }

        func pointer(onPanel on: Bool) {
            if on { due?.cancel(); due = nil } else { left() }
        }

        /// Off the row or the panel. Where the pointer is then says whether
        /// it left them, not which of the two was heard last. A line's menu
        /// keeps the panel; it asks again as it closes (ActionMenu.close).
        func left() {
            guard !held else { return }
            after(Self.leave) { [weak self] in
                guard let self, up != nil, !held, !ActionMenu.isOpen else { return }
                // Still over it (a line's menu closed): the next way out counts.
                if inside?() == true { exit?.arm() } else { up = nil }
            }
        }

        private func after(_ delay: TimeInterval, _ act: @escaping () -> Void) {
            due?.cancel()
            let work = DispatchWorkItem(block: act)
            due = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    var body: some View {
        let lines = AgentRow.lines(in: browser)
        ScrollViewReader { reader in
            ThreadScrollView(.vertical) { rows(lines).padding(Self.inset) }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(height(lines), Self.row * 7.5))
                .onChange(of: model.chosen) { _, chosen in
                    if lines.indices.contains(chosen) { reader.scrollTo(lines[chosen].id) }
                }
        }
        .frame(maxWidth: .infinity)
        .modifier(AgentRowGround())
        .background { if let away { ClickZone(away: away) } }
        .focusable()
        .focusEffectDisabled()
        .focused($typing)
        .onKeyPress(.downArrow) { model.chosen = min(max(0, lines.count - 1), model.chosen + 1); return .handled }
        .onKeyPress(.upArrow) { model.chosen = max(0, model.chosen - 1); return .handled }
        .onKeyPress(.return) { pick(lines); return .handled }
        .onKeyPress(.escape) { open = false; return .handled }
        .onExitCommand { open = false }
        .onChange(of: lines.map(\.id)) { _, ids in
            model.chosen = min(model.chosen, max(0, ids.count - 1))
            if let hovered, !ids.contains(hovered) { self.hovered = nil }
        }
        .onHover { model.pointer(onPanel: $0) }
        .background { AgentRowExit(model: model) }
        .onAppear { if model.held { DispatchQueue.main.async { typing = true } } }
        .onChange(of: model.held) { _, held in if held { typing = true } }
    }

    private func rows(_ lines: [AgentRow.Line]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                if seamed(lines, at: index) {
                    Rectangle()
                        .fill(Omnibox.seam)
                        .frame(height: 1)
                        .padding(.horizontal, 6)
                        .frame(height: Self.seam)
                }
                row(line, index: index, lines: lines).id(line.id)
            }
        }
    }

    /// The finished ones start here, under what still works.
    private func seamed(_ lines: [AgentRow.Line], at index: Int) -> Bool {
        index > 0 && lines[index].part == .earlier && lines[index - 1].part != .earlier
    }

    private func row(_ line: AgentRow.Line, index: Int, lines: [AgentRow.Line]) -> some View {
        let plate = RowPlate.column
        // The tab's own square, as far from the line's end as in a tab's row.
        let inset = plate.inset
        let over = hovered == line.id
        let lit = over || (hovered == nil && model.held && index == model.chosen)
        return HStack(spacing: 12) {
            Group {
                if let tab = line.tab {
                    Mark(icon: tab.displayIcon, letter: tab.monogram, size: 16)
                } else {
                    StillFace(pose: .watch, size: 16, tint: Palette.ink)
                }
            }
            .frame(width: 16)
            // The title over its words: what it asks, what it does, how
            // long ago. A column's width has no room for both on one line.
            VStack(alignment: .leading, spacing: 1) {
                title(line)
                Text(subtitle(line))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Palette.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // design: with the list's inset, its icon stands where the row's own does
        .padding(.leading, SideBar.inner - Self.inset)
        .padding(.trailing, plate.side + inset + 4) // design: room for the agent's mark or the cross, which share one place
        .frame(height: Self.row)
        .background {
            if lit {
                RoundedRectangle(cornerRadius: Self.corner - Self.inset, style: .continuous).fill(Omnibox.chosenFill) // design: concentric with the list's corners
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // Meant for the row that was here a moment ago: it keeps the list up.
            guard !model.fresh else { model.held = true; return }
            model.chosen = index
            pick(lines)
        }
        .steadyMenu(actions: true) { more(line) }
        // The agent's mark and the cross share one place: under the pointer
        // the mark goes and the cross is there.
        .overlay(alignment: .trailing) {
            end(line)
                .frame(width: plate.side, height: plate.side)
                .padding(.trailing, inset)
                .opacity(over && !line.tabs.isEmpty ? 0 : 1)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .trailing) {
            if !line.tabs.isEmpty {
                AgentRowCross(plate: plate, label: closeLabel(line)) { if model.fresh { model.held = true } else { close(line) } }
                    .padding(.trailing, inset)
                    .opacity(over ? 1 : 0)
                    .allowsHitTesting(over)
                    .accessibilityHidden(!over)
            }
        }
        .onHover { on in
            if on { hovered = line.id; model.chosen = index }
            else if hovered == line.id { hovered = nil }
        }
        .animation(still ? nil : .easeOut(duration: 0.12), value: over)
    }

    private func title(_ line: AgentRow.Line) -> some View {
        Text(line.title)
            .font(.system(size: 13.5))
            .foregroundStyle(Palette.ink)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func subtitle(_ line: AgentRow.Line) -> String {
        line.part == .earlier && line.count > 1 ? "\(line.count) tabs \u{00B7} \(line.words)" : line.words
    }

    /// The hand on what asks, the face on what works; nothing on the rest.
    @ViewBuilder private func end(_ line: AgentRow.Line) -> some View {
        switch line.part {
        case .asks:
            if let tab = line.tab { AgentFace(tab: tab, size: 15, tint: Palette.ink, tip: false) }
        case .working:
            StillFace(pose: .watch, size: 15, tint: Palette.muted)
        case .earlier:
            EmptyView()
        }
    }

    @ViewBuilder private func more(_ line: AgentRow.Line) -> some View {
        let id = line.session.id
        if agents.hasChat(id) {
            Button("Show Chat", mark: FieldAnswer.mark(line.session.cli)) { open = false; browser.showChat(id) }
        }
        if line.session.state.live, line.session.agent != .external {
            Button(Folders.stopping(line.session), mark: "stop") { _ = agents.stop(id) }
        }
        if line.tabs.count == 1, let tab = line.tab {
            Divider()
            TabMenu(browser: browser, tab: tab, tucked: true, close: { browser.close(tab) })
        } else if !line.tabs.isEmpty {
            // A site's several: each act is for all of them, and says so.
            let n = line.tabs.count
            Divider()
            Button("Move \(n) Tabs to Today", mark: "yab.person.left") { browser.takeIn(line.tabs) }
            Button("Pin \(n) Tabs", mark: "pin") { browser.pin(line.tabs) }.disabled(browser.blank)
            Button("Bookmark \(n) Tabs", mark: "yab.bookmark.plus") { browser.keep(line.tabs) }
            Divider()
            Button("Copy \(n) URLs", mark: "link") { browser.copyAddresses(line.tabs) }
            Button("Copy \(n) Markdown Links", mark: "markdown") { browser.copyMarkdownLink(line.tabs) }
            Divider()
            Button(closeLabel(line), mark: "yab.tabs.x") { close(line) }
        }
    }

    private func closeLabel(_ line: AgentRow.Line) -> String {
        line.tabs.count == 1 ? "Close Tab" : "Close \(line.tabs.count) Tabs"
    }

    private func close(_ line: AgentRow.Line) {
        for tab in line.tabs { browser.close(tab) }
    }

    private func pick(_ lines: [AgentRow.Line]) {
        guard lines.indices.contains(model.chosen) else { return }
        let line = lines[model.chosen]
        open = false
        AgentRow.open(line, in: browser)
    }

    private func height(_ lines: [AgentRow.Line]) -> CGFloat {
        let seams = lines.indices.filter { seamed(lines, at: $0) }.count
        return 2 * Self.inset + CGFloat(lines.count) * Self.row + CGFloat(seams) * Self.seam
    }
}

/// Hears the pointer leave the list. The list comes up under a pointer that
/// may never move on it, and a hover that saw no way in reports no way out:
/// this area takes the pointer to be inside from the start.
private struct AgentRowExit: NSViewRepresentable {
    let model: AgentRowPanel.Model

    final class Area: NSView {
        var gone: () -> Void = {}
        private var area: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if area == nil { arm() }
        }

        func arm() {
            if let area { removeTrackingArea(area) }
            let made = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .assumeInside], owner: self)
            addTrackingArea(made)
            area = made
        }

        override func mouseExited(with event: NSEvent) { gone() }
    }

    func makeNSView(context: Context) -> Area {
        let area = Area()
        area.gone = { [weak model] in model?.left() }
        model.exit = area
        return area
    }

    func updateNSView(_ area: Area, context: Context) {}
}

/// The list's glass, with the row's corners.
private struct AgentRowGround: ViewModifier {
    @Environment(\.agentRowGrown) private var grown

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: SideBar.radius, style: .continuous)
        AgentRowReach(grown: grown, from: SideBar.row) { content }
            .clipShape(shape)
            .background { FieldGlass(shape: shape, lifted: true) }
    }
}

/// How much of the list has come up out of the row, 0 to 1.
private struct AgentRowGrowth: ViewModifier, Animatable {
    var grown: CGFloat
    var animatableData: CGFloat { get { grown } set { grown = newValue } }

    func body(content: Content) -> some View {
        content
            .environment(\.agentRowGrown, grown)
            .opacity(min(1, grown * 2))
    }
}

/// The list from its foot up, as tall as the row at first and as itself at
/// last: its lines stand still while its top edge rises.
private struct AgentRowReach: Layout {
    let grown: CGFloat
    let from: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let full = subviews.first?.sizeThatFits(proposal) ?? .zero
        return CGSize(width: full.width, height: min(full.height, from + (full.height - from) * grown))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.maxY), anchor: .bottomLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

private struct AgentRowGrownKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }
private extension EnvironmentValues {
    var agentRowGrown: CGFloat {
        get { self[AgentRowGrownKey.self] }
        set { self[AgentRowGrownKey.self] = newValue }
    }
}

/// A tab's cross, on the same square, at a panel line's end.
private struct AgentRowCross: View {
    let plate: RowPlate
    let label: String
    let close: () -> Void
    @State private var pressed = false
    @State private var on = false
    @Environment(\.tone) private var tone
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: close) {
            MinusCross(open: 1)
                .stroke(style: StrokeStyle(lineWidth: plate.cross / 8, lineCap: .round))
                .frame(width: plate.cross, height: plate.cross)
                .foregroundStyle(on ? Palette.ink.opacity(0.75) : Palette.muted(on: tone))
                .frame(width: plate.side, height: plate.side)
                .background { if on { plate.square() } }
                .contentShape(RoundedRectangle(cornerRadius: plate.radius, style: .continuous))
                .scaleEffect(pressed && !reduceMotion ? 0.9 : 1)
                .animation(pressed ? Press.down : Press.up, value: pressed)
        }
        .buttonStyle(Held(pressed: $pressed))
        .focusable(false)
        .onHover { on = $0 }
        .keyTip(label)
        .accessibilityLabel(label)
    }
}

extension AgentRow {
    /// One line of the row's panel: a tab, or for a site's several done
    /// tabs the newest of them, the others counted.
    struct Line: Identifiable {
        enum Part: Int {
            case asks, working, earlier
            var title: String {
                switch self {
                case .asks: return "Needs You"
                case .working: return "At Work"
                case .earlier: return "Earlier"
                }
            }
        }
        let part: Part
        let session: Agents.Session
        /// The tab it opens; nil for a routine's run that has opened none.
        let tab: Tab?
        /// Every tab it stands for, for Close.
        let tabs: [Tab]
        /// What asks, what the agent does, or how long ago.
        let words: String
        let title: String
        let id: String
        var count: Int { max(1, tabs.count) }

        @MainActor
        init(part: Part, session: Agents.Session, tab: Tab?, tabs: [Tab], words: String) {
            self.part = part
            self.session = session
            self.tab = tab
            self.tabs = tabs
            self.words = words
            title = tab?.label ?? (session.title ?? session.name)
            id = tab.map { $0.id.uuidString } ?? session.id
        }
    }

    /// The list's lines: what asks, then what works, then the rest newest
    /// first.
    static func lines(in browser: Browser) -> [Line] {
        var asks: [Line] = [], working: [Line] = [], earlier: [Line] = []
        var sites: [String: Int] = [:]
        for worker in workers(in: browser) {
            if worker.tabs.isEmpty {
                if worker.busy {
                    working.append(Line(part: .working, session: worker.session, tab: nil, tabs: [], words: worker.words))
                }
                continue
            }
            for tab in worker.tabs {
                if let ask = tab.handoff {
                    asks.append(Line(part: .asks, session: worker.session, tab: tab, tabs: [tab], words: ask))
                } else if worker.busy {
                    working.append(Line(part: .working, session: worker.session, tab: tab, tabs: [tab], words: worker.words.isEmpty ? "Working" : worker.words))
                } else {
                    // A site's several done tabs are one line: the newest.
                    let site = tab.address?.host() ?? tab.id.uuidString
                    if let at = sites[site] {
                        let line = earlier[at]
                        let newest = tab.touched > (line.tab?.touched ?? .distantPast) ? tab : line.tab
                        earlier[at] = Line(part: .earlier, session: newest === tab ? worker.session : line.session,
                                           tab: newest, tabs: line.tabs + [tab], words: ago(newest?.touched ?? tab.touched))
                    } else {
                        sites[site] = earlier.count
                        earlier.append(Line(part: .earlier, session: worker.session, tab: tab, tabs: [tab], words: ago(tab.touched)))
                    }
                }
            }
        }
        earlier.sort { ($0.tab?.touched ?? .distantPast) > ($1.tab?.touched ?? .distantPast) }
        return asks + working + earlier
    }

    /// Picked: its tab in front, or a tab-less run's chat.
    static func open(_ line: Line, in browser: Browser) {
        if let tab = line.tab { browser.select(tab) }
        else if Agents.shared.hasChat(line.session.id) { browser.showChat(line.session.id) }
    }

    /// How long ago, as short as a tab's line has room for: "now", "4m ago", "2h ago", "3d ago".
    static func ago(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m ago"
        case ..<86_400: return "\(Int(seconds / 3600))h ago"
        default: return "\(Int(seconds / 86_400))d ago"
        }
    }
}

extension Browser {
    /// An agent's tabs made yours: out from behind its row to where a new
    /// tab of Today's goes, in their order, never closed with the agent's.
    func takeIn(_ group: [Tab]) {
        let theirs = group.filter { $0.agent != nil && !Agents.shared.sealed($0) }
        guard !theirs.isEmpty else { return }
        for tab in theirs.reversed() {
            folderBook.keep(tab)
            toToday(tab)
        }
        folderBook.refresh()
        writeSession(now: true)
    }

    /// Take Over: the agent waits, and a tab it had opened for itself is
    /// yours from here, among Today's, where nothing closes it. The agent
    /// stays a guest in it, so Hand Back still gives it the page.
    func takeOver(_ tab: Tab) {
        AgentFeed.shared.drive(tab)
        guard AgentFeed.shared.driving.contains(tab.id), tab.bench, let agent = tab.agent, !Agents.shared.sealed(tab) else { return }
        // The guest first: with neither, the wheel would have nobody to go back to.
        tab.guest = agent
        tab.adopt()
        tab.agent = nil
        toToday(tab)
        folderBook.refresh()
        writeSession(now: true)
    }

    private func toToday(_ tab: Tab) {
        guard tab.pin == nil, !tab.kept, tabs.contains(where: { $0 === tab }) else { return }
        move(tab, to: min(keptEnd, tabs.count - 1))
    }
}
