import SwiftUI
import CoreMotion

/// How the iPhone leans while the first run is on screen, from the
/// accelerometer and gyroscope (device motion's gravity), so the pages'
/// drawing moves a little with the hand: far things one way, near things the
/// other, the way a lens shifts. The way it is held when the welcome comes up
/// is the middle, and the middle follows a new way of holding it slowly.
/// Off with Reduce Motion, in named states, and where there is no motion
/// (the simulator). Device motion needs no permission.
///
/// Two things keep it off the main thread's back, because the chain's morphs
/// are interpolated there and a frame spent redrawing the field is a frame
/// the morph does not get:
///
/// 1. Motion arrives on a queue of its own and is smoothed there. The main
///    actor hears from it only when the lean actually changed.
/// 2. A change under `step` moves nothing anyone can see (a tenth of a point
///    at the deepest layer), so it is not published at all. A phone held
///    still, which still wobbles in the hand, costs nothing.
@MainActor
@Observable
final class FirstRunTilt {
    static let shared = FirstRunTilt()

    /// -1 (leaning left, or the top away) to 1 (right, or the top near).
    private(set) var x: CGFloat = 0
    private(set) var y: CGFloat = 0

    /// Below this the offset changes by less than a tenth of a point at the
    /// deepest layer, which no screen can draw differently.
    private static let step: CGFloat = 0.01

    @ObservationIgnored private let manager = CMMotionManager()
    @ObservationIgnored private var users = 0
    /// Read and written only on `queue`.
    @ObservationIgnored nonisolated(unsafe) private var rest: CGPoint?
    @ObservationIgnored nonisolated(unsafe) private var smoothed: CGPoint = .zero
    @ObservationIgnored nonisolated(unsafe) private var published: CGPoint = .zero

    @ObservationIgnored private lazy var queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "dev.serafim.fast.first-run-tilt"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()

    func start() {
        users += 1
        guard users == 1, !Motion.disabled, !Motion.reduced, manager.isDeviceMotionAvailable else { return }
        manager.deviceMotionUpdateInterval = 1 / 60
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let gravity = motion?.gravity else { return }
            lean(CGPoint(x: gravity.x, y: gravity.y))
        }
    }

    /// Every user gone, or the first run over: the sensor stops. It used to
    /// lean on `onDisappear` alone, so a run that ended another way left it
    /// turning for the rest of the session.
    func stop(all: Bool = false) {
        users = all ? 0 : max(0, users - 1)
        guard users == 0 else { return }
        manager.stopDeviceMotionUpdates()
        queue.cancelAllOperations()
        rest = nil
        smoothed = .zero
        published = .zero
        x = 0
        y = 0
    }

    /// On `queue`: the middle, the smoothing and the decision to say anything.
    private nonisolated func lean(_ gravity: CGPoint) {
        var middle = rest ?? gravity
        // A new way of holding it becomes the middle over a few seconds.
        middle.x += (gravity.x - middle.x) * 0.012
        middle.y += (gravity.y - middle.y) * 0.012
        rest = middle
        // A quarter of a turn's gravity (about 15°) is the whole way.
        let nx = max(-1, min(1, (gravity.x - middle.x) / 0.26))
        let ny = max(-1, min(1, (gravity.y - middle.y) / 0.26))
        // Smoothed, so the hand's tremor never shows.
        smoothed.x += (nx - smoothed.x) * 0.16
        smoothed.y += (ny - smoothed.y) * 0.16
        let next = smoothed
        guard abs(next.x - published.x) >= Self.step || abs(next.y - published.y) >= Self.step else { return }
        published = next
        Task { @MainActor [weak self] in
            guard let self, users > 0 else { return }
            x = next.x
            y = next.y
        }
    }
}

/// A layer of the first run's drawing at `depth`: positive comes toward the
/// hand (moves with the lean), negative lies behind (moves against it). Only
/// this modifier reads the tilt, so a frame of motion redraws nothing else.
/// Put it on a band of the drawing rather than on each piece: one of these is
/// one view to invalidate, and the field has two dozen pieces in it.
struct Parallax: ViewModifier {
    let depth: CGFloat

    func body(content: Content) -> some View {
        let tilt = FirstRunTilt.shared
        content.offset(x: tilt.x * depth, y: -tilt.y * depth)
    }
}

extension View {
    func parallax(_ depth: CGFloat) -> some View { modifier(Parallax(depth: depth)) }
}
