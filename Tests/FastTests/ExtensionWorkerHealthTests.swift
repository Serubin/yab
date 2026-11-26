import Foundation
import Testing
@testable import Fast

/// A worker is healthy by what its own shim said (ExtensionWorkerHealth):
/// WebKit's host page answers loadBackgroundContent with no worker behind it.
@MainActor
@Suite(.serialized)
struct ExtensionWorkerHealthTests {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1000)

    @Test func noReportIsNoWorker() {
        #expect(!ExtensionWorkerHealth.healthy(started: nil, reported: nil))
        #expect(!ExtensionWorkerHealth.healthy(started: t0, reported: nil))
    }

    @Test func aReportSinceTheLastStartIsAWorker() {
        #expect(ExtensionWorkerHealth.healthy(started: t0, reported: t0.addingTimeInterval(5)))
        // Reported with no start heard: the start came before this context was watched.
        #expect(ExtensionWorkerHealth.healthy(started: nil, reported: t0))
    }

    @Test func aStartAfterTheLastReportWaitsForANewOne() {
        #expect(!ExtensionWorkerHealth.healthy(started: t0.addingTimeInterval(10), reported: t0))
    }

    @Test func aStalledStepIsNotCounted() {
        #expect(ExtensionWorkerHealth.counted(.seconds(5), took: .seconds(5)) == .seconds(5))
        #expect(ExtensionWorkerHealth.counted(.seconds(5), took: .milliseconds(7400)) == .seconds(5))
        #expect(ExtensionWorkerHealth.counted(.seconds(5), took: .seconds(40)) == .zero)
    }

    @Test func aStallDoesNotUseUpTheGrace() async {
        // A 1.5 s grace in 0.5 s steps, the main thread held 2 s inside it: a
        // wall-clock wait would be over; this one still has the held step to make up.
        let clock = ContinuousClock()
        let began = clock.now
        var held = false
        await ExtensionWorkerHealth.wait(.milliseconds(1500), step: .milliseconds(500)) {
            if !held, clock.now - began > .milliseconds(400) {
                held = true
                let until = Date().addingTimeInterval(2)
                while Date() < until {}
            }
            return false
        }
        #expect(clock.now - began >= .milliseconds(3400))
    }

    @Test func theWaitEndsOnceHealthy() async {
        let clock = ContinuousClock()
        let began = clock.now
        await ExtensionWorkerHealth.wait(.seconds(30), step: .milliseconds(100)) { clock.now - began > .milliseconds(250) }
        #expect(clock.now - began < .seconds(2))
    }

    private typealias Process = ExtensionWorkerHealth.ContentProcess

    @Test func aFormerHostThatKeptTheWorkerIsStale() {
        // WebKit's idle unload took the page out of 50471, which kept the worker; reloaded workers failed there.
        let census: [Process] = [.init(pid: 50471, pages: 0), .init(pid: 68186, pages: 1), .init(pid: 54909, pages: 0)]
        #expect(ExtensionWorkerHealth.staleHosts([census], hosts: [50471, 68186], spare: []) == [50471])
    }

    @Test func onlyItsOwnFormerHostsAreStale() {
        let census: [Process] = [
            .init(pid: 10, pages: 0), .init(pid: 11, pages: 2), .init(pid: 12, pages: 0),
            .init(pid: 14, pages: 0), .init(pid: 0, pages: 0),
        ]
        #expect(ExtensionWorkerHealth.staleHosts([census], hosts: [10, 11, 13, 14, 0], spare: [14]) == [10])
        #expect(ExtensionWorkerHealth.staleHosts([census], hosts: [], spare: []).isEmpty)
        #expect(ExtensionWorkerHealth.staleHosts([], hosts: [10], spare: []).isEmpty)
    }

    @Test func aHostThatTakesAPageInEitherCensusIsNotStale() {
        let first: [Process] = [.init(pid: 20, pages: 0), .init(pid: 21, pages: 0), .init(pid: 22, pages: 0)]
        let second: [Process] = [.init(pid: 20, pages: 0), .init(pid: 21, pages: 1)]
        #expect(ExtensionWorkerHealth.staleHosts([first, second], hosts: [20, 21, 22], spare: []) == [20])
        #expect(ExtensionWorkerHealth.staleHosts([second, first], hosts: [20, 21, 22], spare: []) == [20])
    }

    /// The incident: a revive recorded the page's process (63418) just before closing the page. It was
    /// spared as the current host, so nothing was ended and the reloaded worker started there.
    @Test func theHostItWasJustUnloadedFromIsStale() {
        let census: [Process] = [.init(pid: 63418, pages: 0), .init(pid: 70001, pages: 1)]
        #expect(ExtensionWorkerHealth.staleHosts([census, census], hosts: [63418], spare: []) == [63418])
        #expect(ExtensionWorkerHealth.staleDecision([census, census], hosts: [63418], spare: []) == .end([63418]))
    }

    @Test func aProcessWithUnknownPagesIsNeverEnded() {
        let census: [Process] = [.init(pid: 30, pages: -1), .init(pid: 31, pages: 0)]
        #expect(ExtensionWorkerHealth.staleHosts([census, census], hosts: [30], spare: []).isEmpty)
        #expect(ExtensionWorkerHealth.staleDecision([census, census], hosts: [30], spare: []) == .skip(.unknownPages([30])))
        // Unknown in one census only is still unknown.
        let known: [Process] = [.init(pid: 30, pages: 0)]
        #expect(ExtensionWorkerHealth.staleDecision([known, census], hosts: [30], spare: []) == .skip(.unknownPages([30])))
        #expect(ExtensionWorkerHealth.staleHosts([census, census], hosts: [30, 31], spare: []) == [31])
    }

    @Test func skipsSayWhy() {
        let census: [Process] = [.init(pid: 40, pages: 1), .init(pid: 41, pages: 0)]
        typealias Health = ExtensionWorkerHealth
        #expect(Health.staleDecision([census], hosts: [], spare: []) == .skip(.noHosts))
        #expect(Health.staleDecision([census], hosts: [0, -1], spare: []) == .skip(.noHosts))
        #expect(Health.staleDecision([], hosts: [40], spare: []) == .skip(.noCensus))
        #expect(Health.staleDecision([census], hosts: [41], spare: [41]) == .skip(.onlySpare))
        #expect(Health.staleDecision([census], hosts: [40], spare: []) == .skip(.allHavePages([40])))
        #expect(Health.staleDecision([census], hosts: [42, 43], spare: []) == .skip(.notInCensus([42, 43])))
        // Present in the first census and gone from the second: not in the process list, and no page seen.
        #expect(Health.staleDecision([census, []], hosts: [41], spare: []) == .skip(.notInCensus([41])))
    }

    /// One extension signed in twice has one address and two controllers; each records only its own pages.
    @Test func twoSignInsOfOneExtensionNeverRecordEachOthersProcesses() {
        let first = NSObject(), second = NSObject()
        let a = ObjectIdentifier(first), b = ObjectIdentifier(second)
        typealias Page = ExtensionWorkerHealth.Page
        let pages: [Page] = [
            .init(pid: 100, scheme: "webkit-extension", host: "abc", owner: a),
            .init(pid: 200, scheme: "webkit-extension", host: "abc", owner: b),
            .init(pid: 300, scheme: "webkit-extension", host: "other", owner: a),
            .init(pid: 400, scheme: "https", host: "abc", owner: a),
            .init(pid: 500, scheme: "webkit-extension", host: "abc", owner: nil),
        ]
        #expect(ExtensionWorkerHealth.hostPIDs(of: pages, scheme: "webkit-extension", host: "abc", owner: a) == [100])
        #expect(ExtensionWorkerHealth.hostPIDs(of: pages, scheme: "webkit-extension", host: "abc", owner: b) == [200])
    }

    @Test func aSkipIsKeyedByItsKindAlone() {
        #expect(ExtensionWorkerHealth.Skip.allHavePages([1]).key == ExtensionWorkerHealth.Skip.allHavePages([2, 3]).key)
        #expect(ExtensionWorkerHealth.Skip.noHosts.key != ExtensionWorkerHealth.Skip.noCensus.key)
    }

    @Test func aLogLineComesOncePerKeyPerTenMinutes() {
        var gate = ExtensionWorkerHealth.LogGate()
        let v1 = gate.allow("a|has-pages", at: t0)
        #expect(v1)
        let v2 = gate.allow("a|has-pages", at: t0.addingTimeInterval(1))
        #expect(!v2)
        let v3 = gate.allow("a|has-pages", at: t0.addingTimeInterval(ExtensionWorkerHealth.LogGate.window - 1))
        #expect(!v3)
        let v4 = gate.allow("a|no-hosts", at: t0.addingTimeInterval(1))
        #expect(v4)
        let v5 = gate.allow("b|has-pages", at: t0.addingTimeInterval(1))
        #expect(v5)
        let v6 = gate.allow("a|has-pages", at: t0.addingTimeInterval(ExtensionWorkerHealth.LogGate.window))
        #expect(v6)
        let v7 = gate.allow("a|has-pages", at: t0.addingTimeInterval(ExtensionWorkerHealth.LogGate.window + 1))
        #expect(!v7)
    }

    @Test func oneBudgetCoversEveryPathAndSaysStoppedOnce() {
        var budget = ExtensionWorkerHealth.ReviveBudget()
        // The wake, ping, errors and check paths all draw from it: the fourth is refused whatever the mix.
        for i in 0..<ExtensionWorkerHealth.Restarts.limit {
            let v8 = budget.request(at: t0.addingTimeInterval(Double(i) * 61))
            #expect(v8 == .allowed)
        }
        let v9 = budget.request(at: t0.addingTimeInterval(200))
        #expect(v9 == .stopped)
        let v10 = budget.request(at: t0.addingTimeInterval(300))
        #expect(v10 == .refused)
        let v11 = budget.request(at: t0.addingTimeInterval(400))
        #expect(v11 == .refused)
        // A healthy report arms the signal again, but the budget itself is time's.
        budget.reportedHealthy()
        let v12 = budget.request(at: t0.addingTimeInterval(500))
        #expect(v12 == .stopped)
        let v13 = budget.request(at: t0.addingTimeInterval(600))
        #expect(v13 == .refused)
        // Room again: allowed, and the next exhaustion is said afresh.
        let later = t0.addingTimeInterval(ExtensionWorkerHealth.Restarts.window + 130)
        let v14 = budget.request(at: later)
        #expect(v14 == .allowed)
        let v15 = budget.request(at: later.addingTimeInterval(61))
        #expect(v15 == .allowed)
        let v16 = budget.request(at: later.addingTimeInterval(122))
        #expect(v16 == .allowed)
        let v17 = budget.request(at: later.addingTimeInterval(183))
        #expect(v17 == .stopped)
    }

    @Test func formerHostsUpLeavesOutTheSpareAndTheGone() {
        let census: [Process] = [.init(pid: 10, pages: 0), .init(pid: 11, pages: 1), .init(pid: 12, pages: 0), .init(pid: 99, pages: 0)]
        #expect(ExtensionWorkerHealth.formerHostsUp(census, hosts: [10, 11, 12, 13], spare: [12]) == [10, 11])
        #expect(ExtensionWorkerHealth.formerHostsUp(census, hosts: [13], spare: []).isEmpty)
        #expect(ExtensionWorkerHealth.formerHostsUp([], hosts: [10], spare: []).isEmpty)
    }

    @Test func onlyHostsThatAllKeepAPageAreHeld() {
        let census: [Process] = [.init(pid: 10, pages: 1), .init(pid: 11, pages: 2), .init(pid: 12, pages: 0), .init(pid: 13, pages: -1)]
        #expect(ExtensionWorkerHealth.heldByPages([census, census], hosts: [10, 11]))
        for hosts: Set<Int32> in [[12], [10, 12], [10, 14], [13], [10, 13], []] {
            #expect(!ExtensionWorkerHealth.heldByPages([census, census], hosts: hosts))
        }
        #expect(!ExtensionWorkerHealth.heldByPages([], hosts: [10]))
        // A page lost, or the process gone, in any one census.
        for later: [Process] in [[.init(pid: 10, pages: 0)], []] {
            #expect(!ExtensionWorkerHealth.heldByPages([census, later], hosts: [10]))
        }
    }

    @Test func aRelaunchIsANewPagelessProcessStartedJustAfterTheEnd() {
        let ended: UInt64 = 5_000_000_000
        let before: [Process] = [.init(pid: 1, pages: 0), .init(pid: 2, pages: 1)]
        // 3 is the relaunch; 4 is too early, 5 too late, 6 and 7 not page-less, 8 the spare, 1 not new, 9 of unknown start.
        let after: [Process] = [
            .init(pid: 1, pages: 0), .init(pid: 3, pages: 0), .init(pid: 4, pages: 0), .init(pid: 5, pages: 0),
            .init(pid: 6, pages: 1), .init(pid: 7, pages: -1), .init(pid: 8, pages: 0), .init(pid: 9, pages: 0),
        ]
        let started: [Int32: UInt64] = [
            1: ended + 1000, 3: ended + 3000, 4: ended - 1, 5: ended + 2_100_000,
            6: ended + 3000, 7: ended + 3000, 8: ended + 3000,
        ]
        #expect(ExtensionWorkerHealth.replacements(before: before, after: after, started: started, endedAt: ended, spare: [8]) == [3])
        let edges: [Int32: UInt64] = [3: ended, 4: ended + ExtensionWorkerHealth.relaunchWindow]
        #expect(ExtensionWorkerHealth.replacements(before: before, after: after, started: edges, endedAt: ended, spare: []) == [3, 4])
    }

    private func process(_ pid: Int32, _ pages: Int, _ workers: Bool?) -> Process {
        .init(pid: pid, pages: pages, workers: workers)
    }

    @Test func aWorkerInItsPagesProcessIsBesideIt() {
        // A suspect still running a worker doesn't matter once the page's own process runs one.
        let census = [process(100, 1, true), process(200, 0, true)]
        #expect(ExtensionWorkerHealth.placement([census, census], page: 100, suspects: [200], spare: []) == .beside)
        #expect(ExtensionWorkerHealth.placement([census], page: 100, suspects: [], spare: []) == .beside)
    }

    @Test func aWorkerInAPagelessSuspectInBothCensusesIsOutside() {
        let census = [process(100, 1, false), process(200, 0, true), process(300, 0, true)]
        #expect(ExtensionWorkerHealth.placement([census, census], page: 100, suspects: [200], spare: []) == .outside(200))
        // 300 runs a worker too but is no suspect: another extension's.
        typealias Placement = ExtensionWorkerHealth.Placement
        let none = Placement.unknown(.noSuspect)
        for changed in [process(200, 0, false), process(200, 1, true)] {
            let other = [process(100, 1, false), changed]
            #expect(ExtensionWorkerHealth.placement([census, other], page: 100, suspects: [200], spare: []) == none)
        }
        #expect(ExtensionWorkerHealth.placement([census, [process(100, 1, false)]], page: 100, suspects: [200], spare: []) == none)
        #expect(ExtensionWorkerHealth.placement([census, census], page: 100, suspects: [200], spare: [200]) == none)
        #expect(ExtensionWorkerHealth.placement([census, census], page: 100, suspects: [], spare: []) == none)
        // The page's process starting its worker between the censuses is not yet a verdict.
        let started = [process(100, 1, true), process(200, 0, true)]
        #expect(ExtensionWorkerHealth.placement([census, started], page: 100, suspects: [200], spare: []) == none)
    }

    @Test func aPlacementThatCannotBeToldSaysWhy() {
        let census = [process(100, 1, false), process(200, 0, true), process(300, 0, true)]
        #expect(ExtensionWorkerHealth.placement([], page: 100, suspects: [200], spare: []) == .unknown(.noCensus))
        let unflagged = [process(100, 1, nil), process(200, 0, nil)]
        #expect(ExtensionWorkerHealth.placement([unflagged, unflagged], page: 100, suspects: [200], spare: []) == .unknown(.noWorkerFlag))
        #expect(ExtensionWorkerHealth.placement([census, census], page: 101, suspects: [200], spare: []) == .unknown(.noPage))
        #expect(ExtensionWorkerHealth.placement([census, census], page: 0, suspects: [200], spare: []) == .unknown(.noPage))
        #expect(ExtensionWorkerHealth.placement([census, census], page: 100, suspects: [200, 300], spare: []) == .unknown(.severalSuspects))
        let shapeless = [process(100, 1, false), process(200, -1, true)]
        #expect(ExtensionWorkerHealth.placement([census, shapeless], page: 100, suspects: [200], spare: []) == .unknown(.unknownPages))
    }

    @Test func restartsAreBoundedThenFreedByTime() {
        var restarts = ExtensionWorkerHealth.Restarts()
        for i in 0..<ExtensionWorkerHealth.Restarts.limit {
            let allowed = restarts.allow(at: t0.addingTimeInterval(Double(i)))
            #expect(allowed)
        }
        let refused = !restarts.allow(at: t0.addingTimeInterval(60))
        #expect(refused)
        let freed = restarts.allow(at: t0.addingTimeInterval(ExtensionWorkerHealth.Restarts.window + 1))
        #expect(freed)
    }
}
