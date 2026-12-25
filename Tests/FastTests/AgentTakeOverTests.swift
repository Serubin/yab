import AppKit
import Foundation
import Testing
@testable import Fast

/// Take Over on a tab an agent opened for itself: it becomes one of Today's
/// and stays, with the agent waiting as its guest. No page is loaded.
@MainActor
@Suite(.serialized)
struct AgentTakeOverTests {
    @MainActor private final class World {
        let browser = Browser(windowID: UUID())
        let session = Agents.shared.attach(name: "Take over fixture")
        let mine = Tab()
        let first = Tab(bench: true)
        let second = Tab(bench: true)
        let previous = AgentFeed.shared.browser

        init() {
            _ = NSApplication.shared
            for (tab, name) in [(mine, "mine"), (first, "first"), (second, "second")] {
                tab.restore(url: URL(string: "http://127.0.0.1:9/\(name)")!, title: name)
            }
            browser.lay([mine, first, second])
            browser.activeID = second.id
            for tab in [first, second] { tab.agent = session.id }
            AgentFeed.shared.browser = browser
            AgentFeed.shared.did(second, .read)
        }

        func dispose() {
            AgentFeed.shared.browser = previous
            Agents.shared.detach(session.id)
            for tab in browser.everyTab { tab.close() }
            browser.letGo()
            if let id = browser.windowID {
                try? FileManager.default.removeItem(at: Store.file("session-window-\(id.uuidString).json"))
            }
        }
    }

    @Test func aTabTakenOverIsOneOfTodays() {
        let w = World()
        defer { w.dispose() }
        #expect(AgentRow.holds(w.second))
        w.browser.takeOver(w.second)
        #expect(AgentFeed.shared.driving.contains(w.second.id))
        #expect(!w.second.bench && w.second.agent == nil && !AgentRow.holds(w.second))
        #expect(w.browser.tabs.first === w.second)
        // The other one stays the agent's.
        #expect(w.first.bench && w.first.agent == w.session.id)
        // Handed back, the agent has the page again and the tab stays yours.
        AgentFeed.shared.handBack(w.second)
        #expect(w.second.worker == w.session.id && !w.second.bench)
    }

    @Test func onlyWaitingLeavesTheTabTheAgents() {
        let w = World()
        defer { w.dispose() }
        AgentFeed.shared.drive(w.second)
        #expect(AgentFeed.shared.driving.contains(w.second.id))
        #expect(w.second.bench && w.second.agent == w.session.id)
    }

    @Test func theCleanupLeavesATabTakenOver() {
        let w = World()
        defer { w.dispose() }
        var now: TimeInterval = 0
        let cleanup = AgentTabCleanup(browsers: { [w.browser] }, session: { $0 == w.session.id ? w.session : nil },
                                      clock: { now }, choice: { .fifteenMinutes }, inspect: { _, answer in answer(false) },
                                      automatic: false)
        w.browser.takeOver(w.second)
        w.browser.activeID = w.mine.id
        cleanup.lookAround()
        now = 60 * 60
        cleanup.sweep()
        #expect(w.browser.tabs.contains { $0 === w.second })
        #expect(!w.browser.tabs.contains { $0 === w.first })
    }

    @Test func movedToTodayTheyKeepTheirOrder() {
        let w = World()
        defer { w.dispose() }
        w.browser.takeIn([w.first, w.second])
        #expect(w.browser.tabs.map(\.id) == [w.first.id, w.second.id, w.mine.id])
        #expect(w.first.worker == nil && w.second.worker == nil && !w.first.bench && !w.second.bench)
    }
}
