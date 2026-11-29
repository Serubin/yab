import Foundation

/// Whether an extension's service worker runs, by what its own shim said: loadBackgroundContent
/// answers for WebKit's host page even when no worker runs behind it.
enum ExtensionWorkerHealth {
    /// Healthy once the worker reported its listeners since it last started, or
    /// since its context loaded when no start was heard; a start alone isn't enough.
    static func healthy(started: Date?, reported: Date?) -> Bool {
        guard let reported else { return false }
        return started.map { reported >= $0 } ?? true
    }

    /// A big worker (Bitwarden's) takes ~10 s to start before the shim's report at 4 s.
    static let grace: Duration = .seconds(45)

    /// Waits `total` of the main thread's running time, a step that overran (a stall) not counted, or until `done`.
    @MainActor
    static func wait(_ total: Duration, step: Duration = .seconds(5), until done: () -> Bool) async {
        var waited = Duration.zero
        while waited < total, !done() {
            let began = ContinuousClock.now
            try? await Task.sleep(for: step)
            waited += counted(step, took: ContinuousClock.now - began)
        }
    }

    static func counted(_ step: Duration, took: Duration) -> Duration {
        took > step * 1.5 ? .zero : step
    }

    /// A WebKit page process as `+[WKProcessPool _webContentProcessInfo]` describes it.
    /// `pages` is -1 when WebKit gave a page list of a shape this doesn't know.
    /// `workers` is its `runningServiceWorkers`; nil on a WebKit without it.
    struct ContentProcess: Equatable {
        let pid: Int32
        let pages: Int
        var workers: Bool? = nil
    }

    /// A page as the census shows it: its process, its address and the controller that owns it.
    struct Page: Equatable {
        let pid: Int32
        let scheme: String?
        let host: String?
        let owner: ObjectIdentifier?
    }

    /// The processes showing a page at one extension's address that belongs to `owner`: the same
    /// extension in another sign-in has the same address and its own controller.
    static func hostPIDs(of pages: [Page], scheme: String?, host: String?, owner: ObjectIdentifier) -> [Int32] {
        pages.filter { $0.owner == owner && $0.scheme == scheme && $0.host == host }.map(\.pid)
    }

    /// Why `staleDecision` ended nothing; the pids are the hosts that kept it from acting.
    enum Skip: Equatable {
        case noHosts
        case noCensus
        case onlySpare
        case unknownPages([Int32])
        case allHavePages([Int32])
        case notInCensus([Int32])

        /// The kind alone, for rate limiting.
        var key: String {
            switch self {
            case .noHosts: "no-hosts"
            case .noCensus: "no-census"
            case .onlySpare: "only-spare"
            case .unknownPages: "unknown-pages"
            case .allHavePages: "has-pages"
            case .notInCensus: "not-in-census"
            }
        }

        var text: String {
            switch self {
            case .noHosts: "no background-page process recorded"
            case .noCensus: "WebKit gave no process list"
            case .onlySpare: "only WebKit's spare process recorded"
            case .unknownPages: "a recorded process has a page list of unknown shape"
            case .allHavePages: "every recorded process still has a page"
            case .notInCensus: "no recorded process is in the process list"
            }
        }
    }

    enum Decision: Equatable {
        case end([Int32])
        case skip(Skip)
    }

    /// The extension's recorded background-page processes (`hosts`) with no page in every one of
    /// `censuses`: where WebKit starts its worker without bindings (WebKit bug 324754). Taken after
    /// the extension's page was unloaded, the host it was just unloaded from is one of them.
    static func staleHosts(_ censuses: [[ContentProcess]], hosts: Set<Int32>, spare: Set<Int32>) -> [Int32] {
        guard case .end(let pids) = staleDecision(censuses, hosts: hosts, spare: spare) else { return [] }
        return pids
    }

    /// What to end, or the one reason for ending nothing. A process of unknown page count is never ended.
    static func staleDecision(_ censuses: [[ContentProcess]], hosts: Set<Int32>, spare: Set<Int32>) -> Decision {
        let known = hosts.filter { $0 > 0 }
        guard !known.isEmpty else { return .skip(.noHosts) }
        guard !censuses.isEmpty else { return .skip(.noCensus) }
        let candidates = known.subtracting(spare)
        guard !candidates.isEmpty else { return .skip(.onlySpare) }
        func pages(_ pid: Int32, in census: [ContentProcess]) -> Int? { census.first { $0.pid == pid }?.pages }
        let stale = candidates.filter { pid in censuses.allSatisfy { pages(pid, in: $0) == 0 } }
        if !stale.isEmpty { return .end(stale.sorted()) }
        let seen = candidates.map { pid in (pid, censuses.map { pages(pid, in: $0) }) }
        let unknown = seen.filter { $0.1.contains(-1) }.map(\.0).sorted()
        if !unknown.isEmpty { return .skip(.unknownPages(unknown)) }
        let paged = seen.filter { $0.1.contains { ($0 ?? 0) > 0 } }.map(\.0).sorted()
        if !paged.isEmpty { return .skip(.allHavePages(paged)) }
        return .skip(.notInCensus(seen.map(\.0).sorted()))
    }

    /// The recorded hosts still running, the spare aside: waited for before the next host page loads.
    static func formerHostsUp(_ census: [ContentProcess], hosts: Set<Int32>, spare: Set<Int32>) -> Set<Int32> {
        hosts.subtracting(spare).intersection(census.map(\.pid))
    }

    /// Each of `hosts` has a page in every census, so none of them can leave. -1 is not a page.
    static func heldByPages(_ censuses: [[ContentProcess]], hosts: Set<Int32>) -> Bool {
        !hosts.isEmpty && !censuses.isEmpty && censuses.allSatisfy { census in
            hosts.allSatisfy { pid in census.contains { $0.pid == pid && $0.pages > 0 } }
        }
    }

    /// How soon after ending a host a new page-less process counts as WebKit's relaunch of it, in microseconds.
    static let relaunchWindow: UInt64 = 2_000_000

    /// WebKit's relaunch of a process Pane just ended: new since, page-less, and started within `window` of it.
    static func replacements(before: [ContentProcess], after: [ContentProcess], started: [Int32: UInt64],
                             endedAt: UInt64, window: UInt64 = relaunchWindow, spare: Set<Int32>) -> Set<Int32> {
        let old = Set(before.map(\.pid))
        let new = after.filter { process in
            guard process.pid > 0, process.pages == 0, !old.contains(process.pid), !spare.contains(process.pid),
                  let start = started[process.pid] else { return false }
            return start >= endedAt && start - endedAt <= window
        }
        return Set(new.map(\.pid))
    }

    /// Where the worker runs, relative to the new background page.
    enum Placement: Equatable {
        case beside
        /// In this page-less process instead: the only case acted on.
        case outside(Int32)
        case unknown(Unplaced)
    }

    enum Unplaced: String, Equatable {
        case noCensus = "WebKit gave no process list"
        case noPage = "its page's process is not in the process list"
        case noWorkerFlag = "WebKit does not say which processes run service workers"
        case unknownPages = "a process has a page list of unknown shape"
        case noSuspect = "no worker seen in its page's process or in one Pane suspects"
        case severalSuspects = "more than one suspect process runs service workers"
    }

    /// `suspects` are the former hosts and relaunches that could hold the worker.
    static func placement(_ censuses: [[ContentProcess]], page: Int32, suspects: Set<Int32>, spare: Set<Int32>) -> Placement {
        guard !censuses.isEmpty else { return .unknown(.noCensus) }
        func seen(_ pid: Int32) -> [ContentProcess] { censuses.compactMap { census in census.first { $0.pid == pid } } }
        let host = seen(page)
        guard host.count == censuses.count else { return .unknown(.noPage) }
        guard host.allSatisfy({ $0.workers != nil }) else { return .unknown(.noWorkerFlag) }
        if host.allSatisfy({ $0.workers == true }) { return .beside }
        guard host.allSatisfy({ $0.workers == false }) else { return .unknown(.noSuspect) }
        let others = suspects.subtracting(spare).subtracting([page])
        if others.contains(where: { seen($0).contains { $0.pages == -1 } }) { return .unknown(.unknownPages) }
        let holding = others.filter { pid in
            let rows = seen(pid)
            return rows.count == censuses.count && rows.allSatisfy { $0.pages == 0 && $0.workers == true }
        }
        guard let outside = holding.first else { return .unknown(.noSuspect) }
        return holding.count == 1 ? .outside(outside) : .unknown(.severalSuspects)
    }

    /// One line per key per `window`, so a check that runs on every restart doesn't fill the log.
    struct LogGate {
        static let window: TimeInterval = 10 * 60
        private var last: [String: Date] = [:]

        mutating func allow(_ key: String, at now: Date = Date()) -> Bool {
            if let before = last[key], now.timeIntervalSince(before) < Self.window { return false }
            last[key] = now
            return true
        }
    }

    /// At most `limit` restarts in `window`, so a worker that can never start isn't restarted for ever.
    struct Restarts {
        static let window: TimeInterval = 15 * 60
        static let limit = 3
        private var times: [Date] = []

        mutating func allow(at now: Date = Date()) -> Bool {
            times.removeAll { now.timeIntervalSince($0) >= Self.window }
            guard times.count < Self.limit else { return false }
            times.append(now)
            return true
        }
    }

    /// Every path that restarts a worker draws from one budget; the refusal that ends it is said once.
    struct ReviveBudget {
        enum Outcome: Equatable {
            case allowed
            /// Refused, and the first refusal since the budget last had room or a worker reported.
            case stopped
            case refused
        }

        private var restarts = Restarts()
        private var told = false

        mutating func request(at now: Date = Date()) -> Outcome {
            if restarts.allow(at: now) {
                told = false
                return .allowed
            }
            defer { told = true }
            return told ? .refused : .stopped
        }

        /// The worker reported its listeners: the next exhaustion is a new one.
        mutating func reportedHealthy() { told = false }
    }
}
