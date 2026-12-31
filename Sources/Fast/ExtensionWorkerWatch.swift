import Foundation

/// A kqueue exit watch on one process, with no timer. The exit is stamped on a queue of its own
/// before the hop to the main thread, so a stalled main thread cannot delay the stamp.
final class ProcessExitWatch {
    let pid: Int32
    let started: UInt64
    private let source: DispatchSourceProcess
    private static let queue = DispatchQueue(label: "pane.extension-worker-exit", qos: .utility)

    /// Nil unless `pid` is running and started at `started`: checked before and after the source is
    /// resumed, so a reused pid is never watched. `exited` gets the stamp, in microseconds since 1970.
    @MainActor
    init?(pid: Int32, started: UInt64, startTime: (Int32) -> UInt64?, exited: @escaping @MainActor (UInt64) -> Void) {
        guard startTime(pid) == started else { return nil }
        self.pid = pid
        self.started = started
        source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: Self.queue)
        source.setEventHandler { [source] in
            let at = UInt64(Date().timeIntervalSince1970 * 1_000_000)
            source.cancel()
            Task { @MainActor in exited(at) }
        }
        source.resume()
        guard startTime(pid) == started else {
            source.cancel()
            return nil
        }
    }

    func cancel() { source.cancel() }
}
