import Foundation

/// A space's row, or the list of spaces, that is there but can't be read
/// (no permission, a disk error) is unreadable, never empty: its
/// file stays, sync is told nothing of it, and it is read again here until
/// it reads. What was opened meanwhile, kept beside the file, joins it.
@MainActor
enum RowRecovery {
    /// Something unreadable reads again: sync draws what came meanwhile.
    static let back = Notification.Name("yab.session.back")

    private static var waiting = false
    private static var pause: TimeInterval = 1

    /// The disk says nothing when a file can be read again, so it is asked:
    /// after a second, then less and less often, every half minute at most.
    static func soon() {
        guard !waiting else { return }
        waiting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + pause) {
            waiting = false
            pause = retry() ? 1 : min(30, pause * 2)
            if Spaces.unreadable || !Session.unreadRows.isEmpty { soon() } else { pause = 1 }
        }
    }

    /// Whether anything reads again. `windows`: a test's own.
    @discardableResult
    static func retry(windows: [Browser]? = nil) -> Bool {
        // The list says `back` itself, whoever finds it reads (Spaces.rejoined).
        var list = Spaces.unreadable
        if list { _ = Spaces.read(); list = !Spaces.unreadable }
        var read = false, again = false
        let windows = windows ?? BrowserWindows.shared.normalBrowsers
        for each in Session.unreadRows where Session.readAgain(each) != nil {
            // What a window has not written yet goes with it.
            if each.space == Space.pinsID { windows.forEach { $0.writePins(now: true) } }
            guard let row = Session.unreadRows.first(where: { $0.space == each.space && $0.window == each.window }),
                  let saved = Session.readAgain(row) else { continue }
            again = true
            // One the disk refused is only tried again, no news.
            if !row.refused { read = true }
            Spaces.pageCounts[row.space] = nil
            // Held whole, it takes the file's place, unless the file is no
            // longer the one it was read from: then the two join.
            let whole = row.whole && Session.same(row)
            if saved.missing, !whole, row.window == nil { Session.lose(row.space) }
            if row.space != Space.pinsID,
               let window = windows.first(where: { $0.windowID == row.window && $0.row(of: row.space) != nil }) {
                if !Session.same(row) { window.unreadRows.insert(row.space) }
                Session.rejoin(row) { window.rejoinRow(row.space, saved: saved.shape) }
                continue
            }
            let joined = row.shape.map { whole ? $0 : SharedPins.recovered(saved.shape, into: $0) }
            Session.rejoin(row) {
                if let joined { Session.write(now: true, space: row.space, window: row.window, joined) }
            }
            if row.space == Space.pinsID {
                let pins = joined ?? saved.shape
                for window in windows { window.unreadRows.remove(row.space) }
                for window in windows where window.pinsShared { window.followPins(pins.tabs, pairs: pins.pairs ?? []) }
            }
        }
        if again { windows.first { $0.windowID == nil }?.takeLeftPins() }
        if again { NotificationCenter.default.post(name: back, object: nil) }
        return read || list
    }
}

extension Browser {
    /// Shared pins whose file couldn't be read when sharing was turned off,
    /// or at a launch with it off: now that it and the home row read, they
    /// are given to that row, as turning it off does.
    func takeLeftPins() {
        guard !pinsShared, !unreadRows.contains(homeSpaceID), Session.there(Space.pinsID) else { return }
        let home = homeSpaceID
        let left = Session.reading(space: Space.pinsID)
        guard left.readable, !left.shape.tabs.isEmpty else { return }
        guard let here = row(of: home) else { SharedPins.handBack(to: home); return }
        // Any sync drew in the row meanwhile are there already.
        let have = Set(here.map { KeptEverywhere.key($0).uuidString })
        let pins = left.shape.without(have)
        var heir = home
        if !pins.tabs.isEmpty {
            heir = SharedPins.heir(onScreen: spaceID, showing: showsShared(spaceID), spacesOn: prefs.usesSpaces, home: home)
            Session.write(now: true, space: Space.pinsID, pins)
            unsharePins(spacesOn: prefs.usesSpaces)
        }
        // Their own file is emptied only once the row they are in now is on
        // disk; refused there, they are given back at the next launch.
        Session.write(now: true, space: heir, clearing: Space.pinsID, Session.read(space: heir))
    }

    /// A row loaded while its file couldn't be read, now that it can: the
    /// file's tabs back in, asleep, ahead of those opened since, each among
    /// its own kind. Nothing is selected or closed. A window that had the
    /// whole row before writes it as it is.
    func rejoinRow(_ space: UUID, saved file: Session.Shape) {
        let onScreen = space == spaceID
        guard let here = row(of: space) else { return }
        var next = here, together = onScreen ? pairs : parked[space]?.pairs ?? []
        if unreadRows.contains(space) {
            let saved = loadRow(space, saved: file)
            let have = Set(here.map(KeptEverywhere.key))
            let back = saved.tabs.filter { !have.contains(KeptEverywhere.key($0)) }
            let shared = here.filter { $0.everywhere != nil }, own = here.filter { $0.everywhere == nil }
            let kinds: [(Tab) -> Bool] = [{ $0.pin != nil }, { $0.pin == nil && $0.kept }, { $0.pin == nil && !$0.kept }]
            next = shared + kinds.flatMap { back.filter($0) + own.filter($0) }
            let ids = Set(back.map(\.id))
            together = saved.pairs.filter { ids.contains($0.first) && ids.contains($0.second) } + together
            if onScreen {
                quietly {
                    lay(next)
                    pairs = together
                }
            } else {
                parked[space]?.tabs = next
                parked[space]?.pairs = together
            }
        }
        writeRow(next, active: onScreen ? activeID : parked[space]?.active, space: space, pairs: together, now: true)
    }
}
