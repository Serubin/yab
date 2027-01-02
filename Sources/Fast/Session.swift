import Foundation

// What was open last time. A list of addresses and their names, and which one
// you were looking at, nothing else, because everything else is either on the
// page or in the history file next door.

enum Session {
    struct Entry: Codable {
        var url: String
        var title: String
        var pin: String?
        /// What you called the tab yourself, if anything. Missing from
        /// sessions written before a tab could be named.
        var name: String?
        /// When it was last looked at, in seconds since 1970, so a tab left
        /// alone overnight is still known to have been, after a relaunch.
        /// Missing from sessions written before it was kept.
        var seen: Double?
        /// Kept above the line (Kept.swift), and the folder of yours it is
        /// in: the folder's id, its name and whether it was open, on each of
        /// its tabs, there being no list of folders apart from them.
        var kept: Bool? = nil
        var folder: String? = nil
        var folderName: String? = nil
        var folderOpen: Bool? = nil
        /// The folders that folder is in, from the top down (Nest.path), on
        /// each of its tabs too; missing for one at the top of the kept, and
        /// from sessions written before a folder could be in another.
        var folderPath: [Step]? = nil
        /// For a search's folder, among today's tabs: the words searched.
        var folderSearch: String? = nil
        /// For a folder you made of today's tabs, among them (Nest.fleeting).
        var folderToday: Bool? = nil
        var folderOrdinaryToday: Bool? = nil
        /// For one a ⌘-click or a ⌥⇧-click made (Nest.linked): its mark is
        /// its site's, or its emoji. Missing from sessions written before.
        var folderLinked: Bool? = nil
        /// A live folder's source, on each of its tabs, and a tab it
        /// brought, what it is (Live.swift).
        var folderLive: Live? = nil
        var live: LiveMark? = nil
        var customMark: String? = nil
        var folderMark: String? = nil
        var folderColor: String? = nil
        /// How many times it has been on screen (Tab.visits), so a tab you
        /// keep coming back to stays awake after a relaunch too.
        var visits: Int? = nil
        /// The tab's own id, the same after a relaunch, which is what sync
        /// knows it by (PLAN-sync.md). Missing from sessions written before.
        var id: String? = nil
        /// How far down the page it was read (Tab.depth).
        var depth: Double? = nil
        /// A pin's or a kept tab's home, the address it was pinned or kept
        /// at, and that page's title (PinnedHome.swift). Missing from
        /// sessions written before: the address it is at.
        var home: String? = nil
        var homeTitle: String? = nil
        /// In a window other than the first: a kept tab or a pin of the
        /// space as every window has it (KeptEverywhere.swift), its id the
        /// list's, read again from the list rather than from here. Missing
        /// from a window's own, and from sessions written before.
        var shared: Bool? = nil
        /// Missing in older sessions means WebKit. Unknown future names are
        /// retained as text and resolve to WebKit in this version.
        var engine: String? = nil
        var engineKind: PageEngineKind { engine.flatMap(PageEngineKind.init(rawValue:)) ?? .webKit }
        /// The engine this entry's tab comes back on.
        @MainActor var restoredEngine: PageEngineKind {
            EngineRules.restored(saved: engineKind, url: URL(string: url), standard: PageEngineFactory.requestedEngine)
        }
    }

    /// Two tabs side by side, by where each stands in `tabs`.
    struct Pair: Codable {
        var first: Int
        var second: Int
        var share: Double
    }

    struct Shape: Codable {
        var tabs: [Entry]
        var active: Int
        /// Missing from sessions written before two tabs could share the
        /// window.
        var pairs: [Pair]? = nil
        /// Left with no tab in front, the field over the page: it comes back
        /// so, as a space does in Arc, never on its first pin or folder tab.
        /// `active` is 0 beside it, which is all a Yab from before reads.
        /// Missing from a row left on a tab, and from sessions written before.
        var nothingInFront: Bool? = nil
        /// Only in a file beside a row that can't be read (`Unread`): it
        /// holds every tab of the row, in place of the row's file last
        /// changed at this time, not only what was opened since.
        var whole: Double? = nil
    }

    /// Whether a tab at this address is written down: a web page, or a page
    /// on this Mac, as a start page of your own pinned (feedback #214),
    /// which Arc keeps and syncs as it is. Never about:blank, a data: or
    /// one of Yab's own pages, except an explicitly pinned Mail door.
    /// Mail's loose page is recreated in its own space, not restored here.
    static func writes(_ url: URL) -> Bool { writes(url, pinned: false) }

    static func writes(_ url: URL, pinned: Bool) -> Bool {
        url.scheme?.hasPrefix("http") == true || url.isFileURL
            || pinned && (url == MailPage.url || url.absoluteString == MailPage.url.absoluteString + "/")
    }

    /// The address a tab is written at, nil for one never written. A pin
    /// or a kept tab on a page no row can hold (an error page, a data:
    /// page, none at all after its page went) is written at its home, the
    /// address it was pinned or kept at: leaving it out of the row, as
    /// every other tab with no such page is, deleted it at the next
    /// relaunch, and with sync on, on every device.
    @MainActor static func address(of tab: Tab) -> URL? {
        if let url = tab.pending ?? tab.address, writes(url, pinned: tab.pin != nil) { return url }
        guard tab.pin != nil || tab.kept, let home = tab.home, writes(home, pinned: true) else { return nil }
        return home
    }

    /// The first space's is the session there always was; another space's
    /// is a file of its own beside it (Spaces.swift).
    private static func file(_ space: UUID?, window: UUID? = nil) -> URL {
        if let window {
            let suffix = space.flatMap { $0 == Space.firstID ? nil : "-\($0.uuidString)" } ?? ""
            return Store.file("session-window-\(window.uuidString)\(suffix).json")
        }
        guard let space, space != Space.firstID else { return Store.file("session.json") }
        return Store.file("session-\(space.uuidString).json")
    }

    /// The row as last written: a row written a moment ago reads back as
    /// written, from memory while its write is still queued, without
    /// waiting for it, and from the disk once it has landed.
    static func read(space: UUID? = nil, window: UUID? = nil) -> Shape {
        reading(space: space, window: window).shape
    }

    /// The row, and whether it is the whole of it. A file that is there but
    /// can't be read is not an empty row: `readable` is false, the shape is
    /// only what was opened since (`Unread`), and nobody may take a tab
    /// missing from it for a closed one.
    static func reading(space: UUID? = nil, window: UUID? = nil) -> (shape: Shape, readable: Bool) {
        MainBudget.chunk("session.read") {
            let file = file(space, window: window)
            if let found = known(file) { return found }
            return readFile(file, space: space ?? Space.firstID, window: window)
        }
    }

    /// The last shape asked to be written to each file whose write has not
    /// landed yet, and how many of its writes are still queued.
    private static let pendingLock = NSLock()
    private static var pending: [URL: (shape: Shape, count: Int)] = [:]

    /// A row whose file is there and can't be read. The
    /// file stays as it is: what is written to the row meanwhile goes into
    /// a file beside it (`to`), and the two are one row again once the
    /// file reads (RowRecovery).
    struct Unread {
        var space: UUID
        var window: UUID?
        /// What was written since, nil for nothing.
        var shape: Shape?
        /// `shape` holds every tab of the row: a window that had read it
        /// before wrote it, so it replaces the file rather than joins it.
        var whole = false
        /// When the file last changed, as it was found: changed since, it
        /// is no longer the one `shape` replaces.
        var changed: Double?
        /// The files beside it `shape` came from, and the one it goes to.
        /// One there that can't be read is neither: never written over, it
        /// joins at a launch that can read it.
        var from: [URL] = []
        var to: URL
        /// The file read, but the joined row could not be written to it.
        var refused = false
        /// The file reads, and the next write is the joined row, to the file
        /// itself (`rejoin`). Until then the row is unread to everyone.
        var rejoining = false
    }
    private static var unread: [URL: Unread] = [:]
    /// Rows being joined: the files beside each go once the row is on disk,
    /// never before.
    private static var joining: [URL: Unread] = [:]
    /// Files read once in this run, what lay beside them settled (`settled`).
    private static var looked: Set<URL> = []
    /// The first read of a file is one step for everyone: whoever comes
    /// while it goes on waits for that file alone, and reads it settled.
    private static var settling: [URL: NSLock] = [:]

    /// Spaces whose row's file was missing when it was read, so nobody here
    /// closed the tabs sync still has in it: they are drawn again from the
    /// journal (SyncCenter.reconcileRows). On disk too, ahead of any row
    /// written after, for Yab may quit before sync next compares.
    static var lost: Set<UUID> {
        pendingLock.lock(); defer { pendingLock.unlock() }
        return losses
    }
    private static var lostFile: URL { Store.file("lost-rows.json") }
    private static var lostRows: Set<UUID>?
    /// Only under `pendingLock`.
    private static var losses: Set<UUID> {
        get {
            if let lostRows { return lostRows }
            // Shut, it would stay so when replaced, and its notes be lost.
            if !FileManager.default.isReadableFile(atPath: lostFile.path) { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lostFile.path) }
            let kept = (try? Data(contentsOf: lostFile)).flatMap { try? JSONDecoder().decode(Set<UUID>.self, from: $0) } ?? []
            lostRows = kept
            return kept
        }
        set { lostRows = newValue }
    }
    static func lose(_ space: UUID) { lost { $0.insert(space) } }
    static func found(_ spaces: Set<UUID>) { lost { $0.subtract(spaces) } }
    private static func lost(_ change: (inout Set<UUID>) -> Void) {
        pendingLock.lock(); defer { pendingLock.unlock() }
        var now = losses
        change(&now)
        guard now != losses else { return }
        losses = now
        writes.async {
            pendingLock.lock()
            let now = losses
            pendingLock.unlock()
            if now.isEmpty { try? FileManager.default.removeItem(at: lostFile) } else { try? JSONEncoder().encode(now).write(to: lostFile, options: .atomic) }
        }
    }

    /// An empty row for a space with no file, so that its absence is taken
    /// for a loss once only. Never over one there or on its way.
    static func start(_ space: UUID) {
        let file = file(space)
        writes.sync {
            guard known(file) == nil, let data = try? JSONEncoder().encode(Shape(tabs: [], active: 0)) else { return }
            try? data.write(to: file, options: .withoutOverwriting)
        }
    }

    /// Whether the first window's row of a space has a file, or a write
    /// under way.
    static func there(_ space: UUID) -> Bool {
        let file = file(space)
        return known(file) != nil || FileManager.default.fileExists(atPath: file.path)
    }

    /// What a relaunch forgets, for tests.
    static func relaunched() {
        settle()
        pendingLock.lock(); defer { pendingLock.unlock() }
        unread = [:]
        joining = [:]
        looked = []
        settling = [:]
        lostRows = nil
    }

    /// Whether what is held of an unread row is the whole of it.
    static func holdsWhole(_ space: UUID, window: UUID?) -> Bool {
        pendingLock.lock(); defer { pendingLock.unlock() }
        return unread[file(space, window: window)]?.whole == true
    }

    /// Whether a row is unread and what is held of it only a part.
    static func holdsPart(_ space: UUID, window: UUID?) -> Bool {
        pendingLock.lock(); defer { pendingLock.unlock() }
        return unread[file(space, window: window)].map { !$0.whole && !$0.rejoining } ?? false
    }

    static var unreadRows: [Unread] {
        pendingLock.lock(); defer { pendingLock.unlock() }
        return Array(unread.values)
    }

    private static func known(_ file: URL) -> (shape: Shape, readable: Bool)? {
        pendingLock.lock(); defer { pendingLock.unlock() }
        if let row = unread[file] { return (row.shape ?? Shape(tabs: [], front: nil), false) }
        return pending[file].map { ($0.shape, true) }
    }

    private static func hasLooked(_ file: URL) -> Bool {
        pendingLock.lock(); defer { pendingLock.unlock() }
        return looked.contains(file)
    }

    /// The lock of `file`'s first read in this run, nil once it was read.
    private static func first(_ file: URL) -> NSLock? {
        pendingLock.lock(); defer { pendingLock.unlock() }
        if looked.contains(file) { return nil }
        let lock = settling[file] ?? NSLock()
        settling[file] = lock
        return lock
    }

    private static func seen(_ file: URL) {
        pendingLock.lock(); defer { pendingLock.unlock() }
        looked.insert(file)
        settling[file] = nil
    }

    private static func landed(_ file: URL) {
        pendingLock.lock(); defer { pendingLock.unlock() }
        guard let entry = pending[file] else { return }
        pending[file] = entry.count > 1 ? (entry.shape, entry.count - 1) : nil
    }

    /// `refused`: read and joined with what lay beside it, but the joined
    /// row couldn't be written.
    private enum Found { case missing, row(Shape), unreadable, damaged, refused(Unread) }

    private static func find(_ file: URL) -> Found {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return .missing }
        catch { return .unreadable }
        return (try? JSONDecoder().decode(Shape.self, from: data)).map(Found.row) ?? .damaged
    }

    /// The same for a row's own file. Read and not a row, it never will be
    /// one: its bytes are set aside, and the row is as lost as with no file.
    private static func look(_ file: URL) -> Found {
        let found = find(file)
        guard case .damaged = found else { return found }
        // Among the writes, so that none lands between the look and the move.
        return writes.sync {
            let found = find(file)
            guard case .damaged = found else { return found }
            Store.quarantine(file)
            return FileManager.default.fileExists(atPath: file.path) ? .unreadable : .missing
        }
    }

    private static func readFile(_ file: URL, space: UUID, window: UUID?) -> (shape: Shape, readable: Bool) {
        if let lock = first(file) {
            lock.lock(); defer { lock.unlock() }
            // Settled by another meanwhile: read as it is now.
            guard first(file) != nil else { return known(file) ?? taken(look(file), file, space: space, window: window) }
            defer { seen(file) }
            return taken(settled(file, space: space, window: window), file, space: space, window: window)
        }
        return taken(look(file), file, space: space, window: window)
    }

    private static func taken(_ found: Found, _ file: URL, space: UUID, window: UUID?) -> (shape: Shape, readable: Bool) {
        switch found {
        case .row(let shape): return (shape, true)
        // No row yet, a new space's or one an import is filling: none in
        // front, so what is put in it is not woken for it either.
        case .missing:
            if window == nil { lose(space) }
            return (Shape(tabs: [], front: nil), true)
        // Taken for an empty row, it was saved over with one, and sync
        // sent its tabs to every device as closed.
        case .unreadable, .damaged: return hold(file, waitingRow(file, space: space, window: window))
        case .refused(let row): return hold(file, row)
        }
    }

    private static func hold(_ file: URL, _ row: Unread) -> (shape: Shape, readable: Bool) {
        pendingLock.lock()
        let row = unread[file] ?? row
        unread[file] = row
        pendingLock.unlock()
        DispatchQueue.main.async { RowRecovery.soon() }
        return (row.shape ?? Shape(tabs: [], front: nil), false)
    }

    private static func beside(_ file: URL, _ word: String) -> URL {
        file.deletingPathExtension().appendingPathExtension(word + ".json")
    }

    /// The files beside `file` holding what was written while it couldn't be
    /// read, the first written first: `<name>.waiting.json`, then
    /// `<name>.waiting-2.json` where that one couldn't be read either.
    static func waiting(_ file: URL) -> [URL] {
        let folder = file.deletingLastPathComponent(), stem = file.deletingPathExtension().lastPathComponent + ".waiting"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).compactMap { name -> (Int, URL)? in
            guard name.hasPrefix(stem), name.hasSuffix(".json") else { return nil }
            let mark = name.dropFirst(stem.count).dropLast(5)
            guard let number = mark.isEmpty ? 1 : mark.hasPrefix("-") ? Int(mark.dropFirst()) : nil else { return nil }
            return (number, folder.appendingPathComponent(name))
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// Where the next goes: the last of `files` if it was read, or a name
    /// nothing has, so one that can't be read is never written over.
    static func waitingNext(_ file: URL, after files: [URL], read: [URL]) -> URL {
        if let last = files.last, last == read.last { return last }
        var number = files.count + 1
        while true {
            let next = beside(file, number == 1 ? "waiting" : "waiting-\(number)")
            if !files.contains(next), !FileManager.default.fileExists(atPath: next.path) { return next }
            number += 1
        }
    }

    /// When a file last changed, readable or not.
    static func changed(_ file: URL) -> Double? {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate
    }

    private static func waitingRow(_ file: URL, space: UUID, window: UUID?) -> Unread {
        let files = waiting(file), at = changed(file)
        let parts = files.compactMap { url -> (url: URL, shape: Shape)? in
            if case .row(let shape) = find(url) { return (url, shape) }
            return nil
        }
        let from = parts.map(\.url), shapes = parts.map(\.shape)
        return Unread(space: space, window: window, shape: shapes.isEmpty ? nil : joined(Shape(tabs: [], front: nil), shapes, changed: at),
                      whole: shapes.contains { replaces($0, at) }, changed: at, from: from, to: waitingNext(file, after: files, read: from))
    }

    /// Whether what was written beside a file is the whole row in its
    /// place: the file is still the one it was written beside, or gone.
    private static func replaces(_ shape: Shape, _ changed: Double?) -> Bool {
        shape.whole.map { changed == nil || $0 == changed } ?? false
    }

    /// A row with what was written beside it, in order. The last whole one
    /// takes the row's place; the rest join it, a later one's word on a tab
    /// over an earlier one's.
    private static func joined(_ row: Shape, _ parts: [Shape], changed: Double?) -> Shape {
        let at = parts.lastIndex { replaces($0, changed) }
        var out = at.map { parts[$0] } ?? row
        for part in parts.prefix(at ?? 0).reversed() { out = SharedPins.recovered(part, into: out) }
        for part in parts.suffix(from: at.map { $0 + 1 } ?? 0) { out = SharedPins.recovered(out, into: part) }
        out.whole = nil
        return out
    }

    /// A row read for the first time in this run, with what an earlier run
    /// left beside it: rows written while it couldn't be read join it, and
    /// one 0.66.0 to 0.66.2 set aside for not reading comes back if it reads
    /// now and nothing was saved in its place since but an empty row. Newer
    /// work wins: the older copy is renamed, kept and never taken again, or
    /// it would return the day the newer tabs are closed.
    private static func settled(_ file: URL, space: UUID, window: UUID?) -> Found {
        var found = look(file)
        if case .unreadable = found { return found }
        let manager = FileManager.default, folder = file.deletingLastPathComponent()
        let stem = file.deletingPathExtension().lastPathComponent + "."
        let names = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(stem) && $0 != file.lastPathComponent }
        guard !names.isEmpty else { return found }
        var row = Shape(tabs: [], front: nil)
        if case .row(let shape) = found { row = shape }

        var since = waitingRow(file, space: space, window: window)
        if let shape = since.shape {
            // The row's file gone, what lies beside it is not all of it.
            if case .missing = found, !since.whole, window == nil { lose(space) }
            // Whole, it is the row; otherwise it joins what the file has.
            row = since.whole ? shape : SharedPins.recovered(row, into: shape)
            guard save(row, file) else {
                since.shape = row
                since.whole = true
                since.refused = true
                return .refused(since)
            }
            since.from.forEach { try? manager.removeItem(at: $0) }
            found = .row(row)
        }
        // By the second each was set aside in, the last first.
        let mark = stem + "unreadable-"
        func second(_ name: String) -> Int { Int(name.dropFirst(mark.count).prefix { $0 != "-" }) ?? 0 }
        var asides = names.filter { $0.hasPrefix(mark) }.sorted { second($0) > second($1) }
        if row.tabs.isEmpty {
            for name in asides {
                let aside = folder.appendingPathComponent(name)
                guard case .row(let shape) = find(aside), !shape.tabs.isEmpty, save(shape, file) else { continue }
                try? manager.removeItem(at: aside)
                asides.removeAll { $0 == name }
                // Older than what sync has of it: no word on the newer tabs.
                if case .missing = found, window == nil { lose(space) }
                row = shape
                found = .row(shape)
                break
            }
        }
        if !row.tabs.isEmpty {
            for name in asides {
                try? manager.moveItem(at: folder.appendingPathComponent(name),
                                      to: folder.appendingPathComponent(stem + "older-" + String(name.dropFirst(mark.count))))
            }
        }
        return found
    }

    private static func save(_ shape: Shape, _ file: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(shape) else { return false }
        return (try? data.write(to: file, options: .atomic)) != nil
    }

    /// An unread row's file as it reads now, nil while it still doesn't.
    /// Gone, it is no row: `missing`.
    static func readAgain(_ row: Unread) -> (shape: Shape, missing: Bool)? {
        switch look(file(row.space, window: row.window)) {
        case .row(let shape): return (shape, false)
        case .missing: return (Shape(tabs: [], front: nil), true)
        case .unreadable, .damaged, .refused: return nil
        }
    }

    /// Whether an unread row's file is still the one it was, or gone.
    static func same(_ row: Unread) -> Bool {
        let now = changed(file(row.space, window: row.window))
        return now == nil || now == row.changed
    }

    /// Its file reads: `write` puts the whole row there, and what was
    /// written beside it goes once that is on disk (`write`, below).
    static func rejoin(_ row: Unread, _ write: () -> Void) {
        let file = file(row.space, window: row.window)
        pendingLock.lock()
        unread[file]?.rejoining = true
        pendingLock.unlock()
        write()
        // Nothing to write: the file is the whole row.
        pendingLock.lock(); defer { pendingLock.unlock() }
        if unread[file]?.rejoining == true { unread[file] = nil }
    }

    /// Where a write to a row goes and what is written, known to readers
    /// from here on: the row's file, or while that can't be read, the one
    /// beside it, `aside` the row as held.
    private static func ask(_ file: URL, _ shape: Shape, whole: Bool?) -> (file: URL, shape: Shape, aside: Unread?) {
        pendingLock.lock(); defer { pendingLock.unlock() }
        var to = file, written = shape, aside: Unread?
        if var row = unread[file] {
            if row.rejoining {
                unread[file] = nil
                row.rejoining = false
                if row.shape != nil { joining[file] = row }
            } else {
                // A window with only a part of the row takes nothing out of
                // the whole of it.
                if whole == false, row.whole, let had = row.shape { written = SharedPins.recovered(had, into: shape) }
                row.shape = written
                if whole == true { row.whole = true }
                unread[file] = row
                written.whole = row.whole ? row.changed : nil
                to = row.to
                aside = row
            }
        }
        pending[to] = (written, (pending[to]?.count ?? 0) + 1)
        return (to, written, aside)
    }

    /// A row's write came through, or didn't. Through, what lay beside it
    /// goes. Refused while joining, the row is unread again, whole as it
    /// was to be written, and tried again; unless a later write is already
    /// on its way, which has it all.
    private static func ended(_ file: URL, _ shape: Shape, saved: Bool) {
        pendingLock.lock()
        guard var row = joining[file], saved || (pending[file]?.count ?? 0) <= 1 else { return pendingLock.unlock() }
        joining[file] = nil
        if !saved {
            row.shape = shape
            row.whole = true
            row.changed = changed(file)
            row.refused = true
            unread[file] = row
        }
        pendingLock.unlock()
        if saved {
            for url in Set(row.from + [row.to]) { try? FileManager.default.removeItem(at: url) }
        } else {
            DispatchQueue.main.async { RowRecovery.soon() }
        }
    }

    /// Every write goes through this queue, one after another, so a later
    /// one never lands under an earlier one. On the main thread a write is
    /// queued and the thread goes on: encoding a row of 150 tabs and the
    /// atomic write are no work for the window. Reads wait for what is
    /// queued (`read`, `settle`). Quitting doesn't wait for a background
    /// queue, and a session handed to one on the way out may never reach
    /// the disk, so what is written inside `land` (the way out) is on disk
    /// before it returns, with everything queued before it.
    private static let writes = DispatchQueue(label: "yab.session", qos: .utility)

    /// Inside `land`: writes asked for with `now` wait for the disk.
    /// Touched on the main thread only.
    private static var landing = 0

    /// Every write asked for so far, on disk.
    static func settle() {
        writes.sync {}
    }

    /// `work`, its writes on disk before this returns, as a quit or a
    /// closing window needs them, and every write queued before them.
    static func land(_ work: () -> Void) {
        landing += 1
        defer {
            landing -= 1
            settle()
        }
        work()
    }

    /// Whether a write asked for `now` from this thread waits for the disk:
    /// on the way out, or off the main thread, where waiting holds up no
    /// window and the caller may be about to exit.
    static func waits(now: Bool, main: Bool, landing: Int) -> Bool {
        now && (landing > 0 || !main)
    }

    /// Posted on the main thread after the first window's row of a space is
    /// on disk, the space as the object: what sync listens for.
    static let written = Notification.Name("yab.session.written")

    /// A recovery can clear its old row only after the destination is on
    /// disk. Both writes use the same queue; an interrupted clear leaves
    /// both copies for the recovery's identity merge on the next launch.
    /// `whole`: whether the writer, a window, has every tab of the row, its
    /// file read or not; nil for a change to the row as `read` gave it.
    static func write(now: Bool = false, space: UUID? = nil, window: UUID? = nil, clearing source: UUID? = nil, whole: Bool? = nil, _ shape: Shape) {
        let row = Session.file(space, window: window)
        // One never read in this run may be there and not read: known
        // before it is written over.
        if known(row) == nil, !hasLooked(row) { _ = readFile(row, space: space ?? Space.firstID, window: window) }
        let (file, written, aside) = ask(row, shape, whole: whole)
        let old = source.map { Session.file($0) }.flatMap { $0 == row || known($0)?.readable == false ? nil : $0 }
        let empty = Shape(tabs: [], active: 0)
        let put = { MainBudget.chunk("session.write") {
            defer { landed(file) }
            guard let data = try? JSONEncoder().encode(written) else { return }
            guard (try? FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true
            )) != nil, (try? data.write(to: file, options: .atomic)) != nil else { return ended(file, shape, saved: false) }
            ended(file, shape, saved: true)
            // The files it was put together from are in this one now.
            for url in aside?.from ?? [] where url != file { try? FileManager.default.removeItem(at: url) }
            // Do not publish an empty pending source. Until the copy has
            // landed it is still readable, and a newer queued source write
            // must keep its own pending value rather than be masked here.
            if let old, let bytes = try? JSONEncoder().encode(empty),
               (try? bytes.write(to: old, options: .atomic)) != nil, let source {
                DispatchQueue.main.async { NotificationCenter.default.post(name: Session.written, object: source) }
            }
            if window == nil, aside == nil {
                DispatchQueue.main.async { NotificationCenter.default.post(name: Session.written, object: space ?? Space.firstID) }
            }
        } }
        // One after another, in the order they were asked for: a later write
        // never lands under an earlier one, however long each takes. `now`
        // means no debounce; it waits for the disk only on the way out.
        if waits(now: now, main: Thread.isMainThread, landing: landing) {
            writes.sync(execute: put)
        } else {
            writes.async(execute: put)
        }
    }

    /// A deleted space's, gone with it.
    /// In the queue with the writes: one still queued for the space lands
    /// before it, not after, over a space already gone.
    static func erase(space: UUID) {
        guard space != Space.firstID else { return }
        let folder = Store.folder, id = space.uuidString
        pendingLock.lock()
        unread = unread.filter { $0.value.space != space }
        joining = joining.filter { $0.value.space != space }
        pendingLock.unlock()
        found([space])
        writes.sync {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                // And what was set aside or written beside them.
                let own = name.hasPrefix("session-\(id).")
                let window = name.hasPrefix("session-window-") && name.contains("-\(id).")
                if own || window { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }
}

extension Session.Shape {
    /// A row with `front` in front, its place in `tabs`, below zero for one
    /// of the shared pins (SharedPins.swift), nil for none at all.
    init(tabs: [Session.Entry], front: Int?, pairs: [Session.Pair]? = nil) {
        self.init(tabs: tabs, active: front ?? 0, pairs: pairs, nothingInFront: front == nil ? true : nil)
    }

    /// The row without the tabs of these ids, its front and pairs following
    /// the ones left.
    func without(_ ids: Set<String>) -> Session.Shape {
        let left = tabs.indices.filter { !(tabs[$0].id.map(ids.contains) ?? false) }
        guard left.count != tabs.count else { return self }
        let at = Dictionary(uniqueKeysWithValues: left.enumerated().map { ($1, $0) })
        let kept = (pairs ?? []).compactMap { pair -> Session.Pair? in
            guard let a = at[pair.first], let b = at[pair.second] else { return nil }
            return Session.Pair(first: a, second: b, share: pair.share)
        }
        return Session.Shape(tabs: left.map { tabs[$0] }, front: front.flatMap { $0 < 0 ? $0 : at[$0] }, pairs: kept.isEmpty ? nil : kept)
    }

    /// The place of the tab in front, below zero for a shared pin, nil when
    /// the row was left with none.
    var front: Int? { nothingInFront == true ? nil : active }
}
