import Foundation
import Testing
@testable import Fast

/// An open menu tracks in a run loop of its own. Opened through `MenuTurn`,
/// it leaves the main queue running: agents and `yab` commands are answered
/// on it, and a page takes its dropdown back through it. A real dropdown in
/// the built app: evals/chromium-tabs/open_select.py. (Here a menu's end
/// would stop the test process's own run loop, so a bare one stands in.)
@MainActor
struct OpenMenuMainQueueTests {
    @Test func theMainQueueRunsInsideALoopOpenedOnTheNextTurn() async {
        let ran = await withCheckedContinuation { done in
            MenuTurn.next {
                var ran = false
                DispatchQueue.main.async { ran = true }
                let limit = Date().addingTimeInterval(2)
                while !ran, Date() < limit { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
                done.resume(returning: ran)
            }
        }
        #expect(ran, "The main queue ran while the loop was open")
    }
}
