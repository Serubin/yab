import Foundation
import Testing
@testable import Fast

@MainActor
@Suite(.serialized)
struct ChromiumTabGroupsTests {
    private func turn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitForScans(_ count: Int, in groups: ChromiumTabGroups) async throws {
        // The queue callback starts Tasks; one dispatch turn does not finish publication.
        let reached = try await Loaded.until(4) { groups.scans == count }
        #expect(reached, "Expected \(count) completed group scans, got \(groups.scans)")
        // Let the task holding refreshing unwind before requesting the next scan.
        await turn()
    }

    /// A window with two tabs, the first in front, and a peek up over it.
    private func peeking() -> (browser: Browser, row: [Tab], peek: Tab) {
        let browser = Browser(windowID: UUID())
        let row = [Tab(configuration: Web.configuration(), factory: .webKitOnly), Tab(configuration: Web.configuration(), factory: .webKitOnly)]
        browser.lay(row)
        browser.activeID = row[0].id
        let peek = Tab(configuration: Web.configuration(), factory: .webKitOnly)
        browser.outside.append(peek)
        browser.peeking = peek
        browser.peekFrom = row[0].id
        return (browser, row, peek)
    }

    private func close(_ browser: Browser) {
        browser.peeking = nil
        browser.outside = []
        browser.letGo()
        try? FileManager.default.removeItem(at: Store.file("session-window-\(browser.windowID!.uuidString).json"))
    }

    @Test func aPeekInFrontIsTheActivePageOfItsWindow() throws {
        try #require(Store.testing)
        let (browser, row, peek) = peeking()
        defer { close(browser) }
        let members = ChromiumTabGroups.members(of: browser)
        #expect(members.tabs.map(\.id) == row.map(\.id) + [peek.id])
        #expect(members.front === peek)
    }

    @Test func aPeekPutAwayLeavesTheWindow() throws {
        try #require(Store.testing)
        let (browser, row, _) = peeking()
        defer { close(browser) }
        browser.peeking = nil
        browser.peekFrom = nil
        let members = ChromiumTabGroups.members(of: browser)
        #expect(members.tabs.map(\.id) == row.map(\.id))
        #expect(members.front === row[0])
    }

    @Test func aPeekInAnotherProfileLeavesTheRowsActivePageActive() throws {
        try #require(Store.testing)
        let (browser, row, peek) = peeking()
        defer { close(browser) }
        let pages = [row[0].id: ("a", "row"), peek.id: ("b", "peek")]
        let active = ChromiumTabGroups.actives(of: browser) { pages[$0.id].map { (profile: $0.0, remote: $0.1) } }
        #expect(active == ["a": "row", "b": "peek"])
    }

    @Test func aPeekWithNoChromiumPageLeavesTheRowsActivePageActive() throws {
        try #require(Store.testing)
        let (browser, row, _) = peeking()
        defer { close(browser) }
        let active = ChromiumTabGroups.actives(of: browser) { $0.id == row[0].id ? (profile: "a", remote: "row") : nil }
        #expect(active == ["a": "row"])
    }

    @Test func changesWaitForConnectionAndCoalesceAfterSetters() async throws {
        let groups = ChromiumTabGroups()
        groups.changed()
        await turn()
        #expect(groups.scans == 0, "A WebKit-only launch has no grouping work")
        groups.start()
        for _ in 0..<100 { groups.changed() }
        #expect(groups.scans == 0, "A setter must finish before reading its state")
        try await waitForScans(1, in: groups)
        #expect(groups.scans == 1)
        groups.changed()
        try await waitForScans(2, in: groups)
        #expect(groups.scans == 2)
    }

    @Test func unchangedStateHasNoPeriodicScanAndReconnectInvalidates() async throws {
        let groups = ChromiumTabGroups()
        groups.start()
        try await waitForScans(1, in: groups)
        let before = groups.scans
        // More than two periods of the removed half-second timer.
        try await Task.sleep(for: .milliseconds(1200))
        #expect(groups.scans == before)
        groups.start()
        try await waitForScans(before + 1, in: groups)
        #expect(groups.scans == before + 1, "A new helper must receive the groups again")
    }
}
