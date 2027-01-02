import AppKit

/// Opens a menu on the run loop's next turn.
///
/// A menu tracks in a run loop of its own and returns once it closes. Opened
/// from a Task or DispatchQueue.main.async, it holds the main queue for as
/// long as it is open, since the queue doesn't run one block inside another:
/// a page's dropdown left open on 2026-12-27 stopped every agent and every
/// `yab` command, and the page itself couldn't take the menu back. A block of
/// the run loop's leaves the queue free.
@MainActor
enum MenuTurn {
    static func next(_ open: @escaping @MainActor () -> Void) {
        // Not while another menu tracks: this one opens when that one closes.
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { MainActor.assumeIsolated { open() } }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}
