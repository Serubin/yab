import AppKit
import Testing
@testable import Fast

/// Two questions on one tab: the second takes the first one's place where
/// the tab is (Browser.nextAsk).
@MainActor @Suite(.serialized)
struct AskQueueTests {
    private func fixture(_ check: (Browser, Tab, Tab) throws -> Void) throws {
        let id = UUID(), browser = Browser(windowID: id)
        let asked = browser.open(URL(string: "about:blank#asked")!, foreground: true)
        let other = browser.open(URL(string: "about:blank#other")!, foreground: true)
        defer {
            browser.dropAsks(asked); browser.dropAsks(other)
            browser.close(asked); browser.close(other); browser.letGo()
            try? FileManager.default.removeItem(at: Store.file("session-window-\(id.uuidString).json"))
        }
        try check(browser, asked, other)
    }

    @Test func aQuestionQueuedWhileTheTabWasBehindComesUpWhenItsTurnComes() throws {
        try fixture { browser, asked, other in
            browser.activeID = other.id
            browser.ask(PageAsk(kind: .devMode, host: "localhost"), on: asked) { _, _ in }
            browser.ask(PageAsk(kind: .leave, host: "localhost"), on: asked) { _, _ in }
            #expect(asked.asks.map(\.parked) == [true, true])
            browser.activeID = asked.id
            #expect(asked.asks.first?.parked == false)
            browser.dismissAsk(asked)
            #expect(asked.asks.map(\.kind) == [.leave])
            #expect(asked.asks.first?.parked == false, "Up over the page in front, not waiting unseen on its tab")
        }
    }

    @Test func theNextQuestionOfATabBehindWaitsOnItsTab() throws {
        try fixture { browser, asked, other in
            browser.activeID = asked.id
            browser.ask(PageAsk(kind: .devMode, host: "localhost"), on: asked) { _, _ in }
            browser.ask(PageAsk(kind: .leave, host: "localhost"), on: asked) { _, _ in }
            browser.activeID = other.id
            let first = try #require(asked.asks.first)
            browser.withdrawAsk(first.id, on: asked)
            #expect(asked.asks.map(\.kind) == [.leave])
            #expect(asked.asks.first?.parked == true)
        }
    }
}
