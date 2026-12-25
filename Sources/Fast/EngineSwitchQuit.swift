import AppKit

/// Complete the cross-engine cookie barrier before entering AppKit's nested
/// terminateLater loop, where main-actor socket continuations can be held.
@MainActor
enum EngineSwitchQuit {
    private static var waiting = false
    private static var prepared = false
    private static var since: CFTimeInterval = 0

    /// How far the barrier has got and when, for a probe of a slow Quit:
    /// nothing on screen says Yab waits here.
    static func mark(_ step: String) {
        guard waiting, Store.testing else { return }
        let ms = Int((CACurrentMediaTime() - since) * 1000)
        FileHandle.standardError.write(Data("YAB_QUIT_COOKIES \(ms) ms \(step)\n".utf8))
    }

    static func deferQuitIfNeeded() -> Bool {
        guard !prepared, ChromiumDRMCookies.hasSessions else { return false }
        guard !waiting else { return true }
        waiting = true
        since = CACurrentMediaTime()
        mark("start")
        var finished = false
        func finish() {
            guard !finished else { return }
            finished = true
            prepared = true
            waiting = false
            Links.leaving = true
            RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        }
        // A dead helper must not make Quit hang. Request timeouts remain
        // bounded separately; a timed-out quit makes no data-transfer promise.
        let deadline = Timer(timeInterval: 5, repeats: false) { _ in
            MainActor.assumeIsolated {
                if !finished {
                    mark("timed out")
                    DebugLog.note("engine-switch-quit", ["result": "cookie barrier timed out"])
                }
                finish()
            }
        }
        RunLoop.main.add(deadline, forMode: .common)
        Task { @MainActor in
            await ChromiumDRMCookies.synchronizeBeforeQuit()
            deadline.invalidate()
            mark("done")
            finish()
        }
        return true
    }
}
