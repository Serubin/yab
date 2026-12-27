import Foundation

/// No missing observation is evidence that a tab is disposable.
enum TabClearPolicy {
    enum Reason: String, Codable, Sendable { case current, retained, remoteUnknown, activityUnknown, active, draft, task, pageUnknown, pageBusy }
    struct Clock: Codable, Equatable, Sendable {
        let date: Date
        let uptime: TimeInterval
        static var now: Clock { Clock(date: Date(), uptime: sinceBoot) }
        /// Seconds since boot, the time the iPhone slept included. The
        /// process's systemUptime stops while the device sleeps, so after a
        /// night it fell hours behind the wall clock, the two never agreed
        /// again and no tab ever aged past 12 hours (register 3376).
        static var sinceBoot: TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 }
        /// The shorter of the two clocks' answers, so a wall clock set forward
        /// never ages a tab. After a restart the boot clock starts over: while
        /// it is behind the old reading, the wall clock alone tells. They were
        /// once asked to agree within 2 seconds, which their ordinary drift
        /// breaks in a few days and a restart at once, and the tab then stayed
        /// for good.
        func elapsed(since old: Clock) -> TimeInterval? {
            let wall = date.timeIntervalSince(old.date), monotonic = uptime - old.uptime
            guard wall >= 0 else { return monotonic >= 0 ? monotonic : nil }
            return monotonic >= 0 ? min(wall, monotonic) : wall
        }
    }
    struct Activity: Codable, Equatable, Sendable {
        var space: Space.ID
        var address: String?
        var last: Clock
    }
    /// Clear pressed by a person, as the Mac's: today's tabs go but the one
    /// in front, what is kept or pinned, the Mac's own, an unsent draft and
    /// a task's. Shared or unobserved is no reason to stay when someone asks;
    /// a page still alive is asked again (WebPool.clearProof), and Undo
    /// brings the batch back.
    static func protectManual(_ tab: Tab, in space: Space, draft: Bool, task: Bool) -> Reason? {
        if tab.id == space.current { return .current }
        if tab.place != .today || space.pins.contains(where: { $0.id == tab.id }) || space.keptTabs.contains(where: { $0.id == tab.id }) { return .retained }
        if tab.onMac { return .remoteUnknown }
        if draft { return .draft }
        if task { return .task }
        return nil
    }

    /// The automatic Clear. Today is this iPhone's own, in sync or not
    /// (docs/sync.md, "Today is each device's own"), so its rows are ours to
    /// close; only a tab open on the Mac isn't. It used to ask for a tab that
    /// had never been in sync since this launch, which with a Mac joined, or
    /// after any relaunch, was none at all.
    static func protect(_ tab: Tab, in space: Space, activity: Activity?, now: Clock,
                        automatic: Bool, draft: Bool, task: Bool) -> Reason? {
        if tab.id == space.current { return .current }
        if tab.place != .today || space.pins.contains(where: { $0.id == tab.id }) || space.keptTabs.contains(where: { $0.id == tab.id }) { return .retained }
        if tab.onMac { return .remoteUnknown }
        if draft { return .draft }
        if task { return .task }
        // The page's address may have moved on by itself (a redirect, a title
        // from sync): the tab is the same one, last used when it was.
        guard let activity, activity.space == space.id,
              let age = now.elapsed(since: activity.last) else { return .activityUnknown }
        if automatic && age < 12 * 60 * 60 { return .active }
        return nil
    }
}
