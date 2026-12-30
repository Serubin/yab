import Foundation
import Testing
@testable import Fast

/// A worker's process that WebKit replaced with one that never showed the extension's page (WebKit
/// bug 324754): which process is the replacement, when an exit is looked into, and what may be ended.
extension ExtensionWorkerHealthTests {
    private typealias Health = ExtensionWorkerHealth
    private typealias Proc = ExtensionWorkerHealth.ContentProcess

    private static let exit: UInt64 = 1_700_000_000_000_000
    private nonisolated static func after(_ ms: UInt64) -> UInt64 { exit + ms * 1000 }

    /// The process that ended is 10 and the extension's page is in 20.
    private func look(_ first: [Proc], _ second: [Proc]? = nil, listed: Set<Int32> = [10, 20, 30],
                      started: [Int32: UInt64] = [40: after(5), 41: after(8)], claimed: Set<Int32> = [10, 20],
                      spare: Set<Int32> = [], loading: Bool = false) -> Health.Replacement {
        Health.replacement([first, second ?? first], listed: listed, started: started, exitedAt: Self.exit, dead: 10, page: 20,
                           claimed: claimed, spare: spare, loading: loading)
    }

    private var base: [Proc] { [.init(pid: 20, pages: 1), .init(pid: 30, pages: 2)] }

    @Test func aReplacementIsTheOnePagelessProcessStartedAsTheWorkerDied() {
        #expect(look(base + [.init(pid: 40, pages: 0)]) == .found(40))
        // WebKit's flag may read false for it between failed starts; identification does not use it.
        #expect(look(base + [.init(pid: 40, pages: 0, workers: false)]) == .found(40))
        #expect(look(base) == .none)
        #expect(look([]) == .none)
    }

    @Test func aProcessShowingAPageIsNeverAReplacement() {
        #expect(look(base + [.init(pid: 40, pages: 1)]) == .none)
        #expect(look(base + [.init(pid: 40, pages: 1)], base + [.init(pid: 40, pages: 0)]) == .none)
    }

    @Test func aProcessThatTakesAPageInTheSecondCensusIsNotAReplacement() {
        #expect(look(base + [.init(pid: 40, pages: 0)], base + [.init(pid: 40, pages: 1)]) == .none)
        // Not in the second census at all: it left again.
        #expect(look(base + [.init(pid: 40, pages: 0)], base) == .none)
    }

    @Test func aProcessWithUnknownPagesIsNeverAReplacement() {
        #expect(look(base + [.init(pid: 40, pages: -1)]) == .none)
        #expect(look(base + [.init(pid: 40, pages: 0)], base + [.init(pid: 40, pages: -1)]) == .none)
    }

    @Test func aProcessListedBeforeTheExitIsNotAReplacement() {
        #expect(look(base + [.init(pid: 40, pages: 0)], listed: [10, 20, 30, 40]) == .none)
    }

    @Test func anotherExtensionsHostIsNeverAReplacement() {
        #expect(look(base + [.init(pid: 40, pages: 0)], claimed: [10, 20, 40]) == .none)
        // The extension's own page process and the dead one are never candidates either.
        let census = base + [.init(pid: 10, pages: 0)]
        #expect(look(census, listed: [30], started: [10: Self.after(5), 20: Self.after(5)], claimed: []) == .none)
    }

    @Test func theSpareIsNeverAReplacement() {
        #expect(look(base + [.init(pid: 40, pages: 0)], spare: [40]) == .none)
        #expect(look(base + [.init(pid: 40, pages: 0), .init(pid: 41, pages: 0)], spare: [40]) == .found(41))
    }

    @Test func aProcessStartedOutsideTheWindowIsNotAReplacement() {
        let census = base + [.init(pid: 40, pages: 0)]
        // Long before the exit, a hundred milliseconds before it (allowed), and past the relaunch window.
        #expect(look(census, started: [40: Self.after(0) - 5_000_000]) == .none)
        #expect(look(census, started: [40: Self.exit - 90_000]) == .found(40))
        #expect(look(census, started: [40: Self.exit - 101_000]) == .none)
        #expect(look(census, started: [40: Self.exit + Health.relaunchWindow]) == .found(40))
        #expect(look(census, started: [40: Self.exit + Health.relaunchWindow + 1]) == .none)
        // A process whose start time can't be read is never taken.
        #expect(look(census, started: [:]) == .none)
    }

    @Test func twoCandidatesAreUnclear() {
        let census = base + [.init(pid: 40, pages: 0), .init(pid: 41, pages: 0)]
        #expect(look(census) == .unclear(.several, [40, 41]))
    }

    @Test func aLoadUnderWayIsUnclear() {
        #expect(look(base + [.init(pid: 40, pages: 0)], loading: true) == .unclear(.loading, [40]))
        #expect(look(base, loading: true) == .none)
    }

    private func action(dead: Int32 = 10, endedByPane: Bool = false, ending: Bool = false, awaitsLoad: Bool = false,
                        reviving: Bool = false, clients: Set<Int32> = [20]) -> Health.ExitAction {
        Health.exitAction(dead: dead, endedByPane: endedByPane, ending: ending, awaitsLoad: awaitsLoad, reviving: reviving, clients: clients)
    }

    @Test func anExitPaneCausedIsIgnored() {
        #expect(action() == .look)
        #expect(action(endedByPane: true) == .ignore(.causedByPane))
        #expect(action(endedByPane: true, ending: true) == .ignore(.causedByPane))
    }

    @Test func anExitDuringRecoveryIsIgnored() {
        #expect(action(ending: true) == .ignore(.recovering))
        #expect(action(awaitsLoad: true) == .ignore(.recovering))
        #expect(action(reviving: true) == .ignore(.recovering))
    }

    @Test func anExitWithNoClientElsewhereIsIgnored() {
        #expect(action(clients: []) == .ignore(.noClient))
        #expect(action(clients: [10]) == .ignore(.noClient))
        #expect(action(clients: [10, 20]) == .look)
    }

    /// A memory-pressure burst ended two workers' processes. The first extension took its replacement
    /// (now one of its hosts), so the second one's lookup sees only its own.
    @Test func anotherExtensionsReplacementInTheSameBurstIsNotTaken() {
        let census = base + [.init(pid: 40, pages: 0), .init(pid: 41, pages: 0)]
        #expect(look(census, claimed: [10, 20, 40]) == .found(41))
        #expect(look(census, claimed: [10, 20, 41]) == .found(40))
        // Neither claimed yet: Pane does not guess.
        #expect(look(census) == .unclear(.several, [40, 41]))
    }

    /// A worker's process that also showed the background page: its replacement is looked for when a tab,
    /// the options page or the popup is a client elsewhere. The page WebKit reloads takes a page, so it is not one.
    @Test func aWorkerProcessThatAlsoHeldThePageIsLookedAt() {
        #expect(action(dead: 10, clients: [10, 77]) == .look)
        let census: [Proc] = [.init(pid: 77, pages: 1), .init(pid: 20, pages: 1), .init(pid: 40, pages: 0)]
        #expect(look(census, claimed: [10]) == .found(40))
        let reloaded: [Proc] = [.init(pid: 77, pages: 1), .init(pid: 20, pages: 1)]
        #expect(look(reloaded, listed: [10, 77], started: [20: Self.after(5)], claimed: [10]) == .none)
    }

    @Test func theWorkersProcessIsTheOneThatRunsWorkers() {
        let census: [Proc] = [.init(pid: 20, pages: 1, workers: true), .init(pid: 30, pages: 0, workers: true)]
        #expect(Health.workerProcess(census, page: 20, hosts: [30], spare: []) == 20)
        let beside: [Proc] = [.init(pid: 20, pages: 1, workers: false), .init(pid: 30, pages: 0, workers: true)]
        #expect(Health.workerProcess(beside, page: 20, hosts: [30], spare: []) == 30)
        #expect(Health.workerProcess(beside, page: 20, hosts: [30], spare: [30]) == nil)
        #expect(Health.workerProcess(beside, page: 20, hosts: [], spare: []) == nil)
        let two = beside + [.init(pid: 31, pages: 0, workers: true)]
        #expect(Health.workerProcess(two, page: 20, hosts: [30, 31], spare: []) == nil)
        let unflagged: [Proc] = [.init(pid: 20, pages: 1), .init(pid: 30, pages: 0)]
        #expect(Health.workerProcess(unflagged, page: 20, hosts: [30], spare: []) == nil)
    }

    @Test func aReplacementIsNeverEnded() {
        let running: [Proc] = [.init(pid: 40, pages: 0, workers: true)]
        let idle: [Proc] = [.init(pid: 40, pages: 0, workers: false)]
        let unsaid: [Proc] = [.init(pid: 40, pages: 0)]
        for census in [running, idle, unsaid] {
            #expect(Health.staleDecision([census, census], hosts: [40], spare: [], replacements: [40]) == .skip(.replacement([40])))
        }
        // A former host that is not a replacement is still ended, whatever it runs.
        #expect(Health.staleDecision([running, running], hosts: [40], spare: []) == .end([40]))
        let both: [Proc] = [.init(pid: 40, pages: 0, workers: true), .init(pid: 50, pages: 0, workers: false)]
        #expect(Health.staleDecision([both, both], hosts: [40, 50], spare: [], replacements: [40]) == .end([50]))
    }

    @Test func staleDecisionNeverEndsAnotherExtensionsHost() {
        let census: [Proc] = [.init(pid: 40, pages: 0), .init(pid: 50, pages: 0)]
        #expect(Health.staleDecision([census, census], hosts: [40, 50], spare: [], others: [40]) == .end([50]))
        #expect(Health.staleDecision([census, census], hosts: [40], spare: [], others: [40]) == .skip(.claimedElsewhere([40])))
        #expect(Health.staleDecision([census, census], hosts: [40, 50], spare: [], others: [40, 50]) == .skip(.claimedElsewhere([40, 50])))
    }

    private func tab(_ scheme: String? = "ext", _ host: String? = "abc", asleep: Bool = false,
                     marked: Bool = false, inFront: Bool = false) -> Health.TabFacts {
        .init(id: UUID(), scheme: scheme, host: host, asleep: asleep, marked: marked, inFront: inFront)
    }

    private func holders(_ tabs: [Health.TabFacts]) -> [UUID] {
        Health.holderTabs(tabs, scheme: "ext", host: "abc")
    }

    @Test func aTabShowingTheExtensionsPageHolds() {
        let shown = tab()
        #expect(holders([shown]) == [shown.id])
    }

    @Test func aClosedOrAsleepTabDoesNotHold() {
        #expect(holders([]).isEmpty)
        #expect(holders([tab(asleep: true)]).isEmpty)
    }

    @Test func anUnmarkedTabOnAWebsiteDoesNotHold() {
        for front in [true, false] {
            #expect(holders([tab("https", "example.com", inFront: front)]).isEmpty)
            #expect(holders([tab(nil, nil, inFront: front)]).isEmpty)
        }
        #expect(Health.holderTabs([tab()], scheme: nil, host: nil).isEmpty)
    }

    @Test func aMarkedTabInFrontHolds() {
        let swapped = tab("https", "example.com", marked: true, inFront: true)
        #expect(holders([swapped]) == [swapped.id])
    }

    @Test func aMarkedTabNotInFrontDoesNotHold() {
        #expect(holders([tab("https", "example.com", marked: true, inFront: false)]).isEmpty)
    }

    @Test func aMarkedAsleepTabDoesNotHold() {
        #expect(holders([tab("https", "example.com", asleep: true, marked: true, inFront: true)]).isEmpty)
    }

    @Test func aSwapFromTheExtensionsOwnPageMarksTheTab() {
        let id = UUID()
        #expect(Health.markedAfterSwap([], tab: id, outgoingWasOwnPage: true) == [id])
    }

    @Test func aSwapFromAnotherExtensionsPageOrAWebsiteMarksNothing() {
        let other = UUID()
        #expect(Health.markedAfterSwap([], tab: UUID(), outgoingWasOwnPage: false).isEmpty)
        #expect(Health.markedAfterSwap([other], tab: UUID(), outgoingWasOwnPage: false) == [other])
    }

    @Test func aMarkSurvivesAnotherSwapOfTheSameTab() {
        let id = UUID()
        let once = Health.markedAfterSwap([], tab: id, outgoingWasOwnPage: true)
        #expect(Health.markedAfterSwap(once, tab: id, outgoingWasOwnPage: false) == [id])
    }

    @Test func aClosedTabsMarkIsDropped() {
        let open = tab("https", "example.com", marked: true, inFront: true)
        #expect(Health.stillMarked([open.id, UUID()], facts: [open]) == [open.id])
        #expect(Health.stillMarked([UUID()], facts: []).isEmpty)
    }

    @Test func aMarkIsDroppedOnceTheTabLeavesTheFront() {
        let front = tab("https", "example.com", marked: true, inFront: true)
        let behind = tab("https", "example.com", marked: true, inFront: false)
        let asleep = tab("https", "example.com", asleep: true, marked: true, inFront: true)
        let closed = UUID()
        let marked: Set<UUID> = [front.id, behind.id, asleep.id, closed]
        // The tab in front keeps its mark; one behind, one asleep and one that closed lose theirs.
        let kept = Health.stillMarked(marked, facts: [front, behind, asleep])
        #expect(kept == [front.id])
        // Selected again later, a tab that lost its mark holds nothing: the next facts read the kept set.
        func facts(_ marks: Set<UUID>) -> [Health.TabFacts] {
            [front, behind, asleep].map { .init(id: $0.id, scheme: $0.scheme, host: $0.host, asleep: $0.asleep, marked: marks.contains($0.id), inFront: true) }
        }
        #expect(Health.stillMarked(kept, facts: facts(kept)) == [front.id])
        #expect(holders(facts(kept)) == [front.id])
    }

    @Test func aMarkedTabDoesNotHoldOnceTheReplacementLeft() {
        let swapped = tab("https", "example.com", marked: true, inFront: true)
        #expect(holders([swapped]) == [swapped.id])
        for path in [Health.RevivePath.check, .wake, .ping, .errors, .died] {
            // While the replacement is up the marked tab holds; once it left, nothing does.
            #expect(Health.reviveGate(path: path, replacementUp: true, holders: 1) == .hold)
            #expect(Health.reviveGate(path: path, replacementUp: false, holders: 1) == .go)
        }
        #expect(Health.atBound(replacementUp: false, holders: 1) == .proceed)
        #expect(Health.atBound(replacementUp: true, holders: 1) == .loadAndHold)
    }

    @Test func anotherExtensionsOrAWebsitesTabDoesNotHold() {
        #expect(holders([tab("ext", "other"), tab("https", "abc")]).isEmpty)
    }

    @Test func twoTabsBothHold() {
        let first = tab(), second = tab(), asleep = tab(asleep: true)
        #expect(Set(holders([first, second, asleep])) == [first.id, second.id])
    }

    @Test func everyPathButTheBenchIsHeldWhileTheReplacementIsUp() {
        for path in [Health.RevivePath.check, .wake, .ping, .errors, .died] {
            #expect(Health.reviveGate(path: path, replacementUp: true, holders: 1) == .hold)
        }
        #expect(Health.reviveGate(path: .bench, replacementUp: true, holders: 1) == .go)
        // A held restart is refused before the budget is asked, so all of it is still there.
        var budget = Health.ReviveBudget()
        for _ in 0..<Health.Restarts.limit { #expect(budget.request() == .allowed) }
        #expect(budget.request() == .stopped)
    }

    @Test func noHoldOnceTheReplacementLeftOrNoTabHolds() {
        for path in [Health.RevivePath.check, .wake, .ping, .errors, .died] {
            #expect(Health.reviveGate(path: path, replacementUp: false, holders: 2) == .go)
            #expect(Health.reviveGate(path: path, replacementUp: true, holders: 0) == .go)
        }
    }

    @Test func aReplacementUpAtTheBoundWithATabOpenIsHeldLoaded() {
        #expect(Health.atBound(replacementUp: true, holders: 1) == .loadAndHold)
        #expect(Health.atBound(replacementUp: true, holders: 3) == .loadAndHold)
    }

    @Test func aReplacementUpAtTheBoundWithNoTabWaitsUnloaded() {
        #expect(Health.atBound(replacementUp: true, holders: 0) == .waitUnloaded)
    }

    @Test func aReplacementGoneAtTheBoundProceeds() {
        #expect(Health.atBound(replacementUp: false, holders: 0) == .proceed)
        #expect(Health.atBound(replacementUp: false, holders: 2) == .proceed)
    }
}
