import QuartzCore
import UIKit

/// A display link on the screen Yab's window stands on, moved to the new one
/// when a fold or an unfold puts the window on another screen.
///
/// CADisplayLink's own init ties a link to UIScreen.main, and an iPhone Duo
/// has two screens: UIScreen.main is the cover (466 by 678) while, unfolded,
/// Yab stands on the inner screen (951 by 669), read on the Duo simulator on
/// 2026-12-21. A link on the dark cover gets no frames: the spaces' morph
/// (SpringValue) stopped at its first frame and the column stood empty on
/// the window's ground, black in Dark Mode (Yab Alpha chat, 0.1.59).
@MainActor
final class ScreenLink {
    /// Held as the link holds it, until invalidated: a link moved to
    /// another screen is made again for the same target.
    private var target: AnyObject?
    private let selector: Selector
    private let configure: (CADisplayLink) -> Void
    private var link: CADisplayLink?
    private weak var screen: UIScreen?

    /// Made and running at once, on the main run loop's common modes, as
    /// every link in Yab was.
    init(target: AnyObject, selector: Selector, configure: @escaping (CADisplayLink) -> Void = { _ in }) {
        self.target = target
        self.selector = selector
        self.configure = configure
        attach()
        Self.live.add(self)
    }

    func invalidate() {
        link?.invalidate()
        link = nil
        target = nil
        Self.live.remove(self)
    }

    private func attach() {
        guard let target else { return }
        let screen = Self.windowScreen
        let link = screen?.displayLink(withTarget: target, selector: selector)
            ?? CADisplayLink(target: target, selector: selector)
        configure(link)
        link.add(to: .main, forMode: .common)
        self.link = link
        self.screen = screen
    }

    /// The window moved (BrowserWorkspaceView's probe hears every fold and
    /// unfold): links still on the screen it left go to the one it is on.
    static func windowMayHaveMoved() {
        guard let now = windowScreen else { return }
        for moving in live.allObjects where moving.link != nil && moving.screen !== now {
            moving.link?.invalidate()
            moving.link = nil
            moving.attach()
        }
    }

    private static let live = NSHashTable<ScreenLink>.weakObjects()

    /// The screen of the scene in front, else of any Yab scene.
    private static var windowScreen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen
    }
}
