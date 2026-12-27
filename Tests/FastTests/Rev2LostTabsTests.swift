import Foundation
import Testing
import SyncKit
import YabStore
@testable import Fast

/// A second reviewer's attempts to break the unreadable rows change.
@MainActor
@Suite(.serialized, .spacesListAlone)
struct Rev2LostTabsTests {
    init() { SyncShapes.register() }

    @MainActor private final class World {
        let work = Space(id: UUID(), name: "Work", icon: "W", ownSignIns: false)
        let ids = (0..<3).map { _ in UUID().uuidString }
        let journal: Journal
        private let kept: [URL: Data]
        private let keys = ["spaces", SharedPins.key, "space.current"]
        private let had: [Any?]
        static var list: URL { Store.file("spaces.json") }
        static var home: URL { Store.file("session.json") }
        static var pins: URL { Store.file("session-\(Space.pinsID.uuidString).json") }
        static var files: [URL] { [list, home, pins] }
        var file: URL { Store.file("session-\(work.id.uuidString).json") }

        init() throws {
            Session.settle()
            kept = Dictionary(uniqueKeysWithValues: World.files.compactMap { url in (try? Data(contentsOf: url)).map { (url, $0) } })
            had = keys.map { Store.settings.object(forKey: $0) }
            journal = try Journal(path: nil, device: "mac")
            Store.settings.set(true, forKey: "spaces")
            Store.settings.set(false, forKey: SharedPins.key)
            Store.settings.set(Space.firstID.uuidString, forKey: "space.current")
            Spaces.relaunched()
            Spaces.write([Space(id: Space.firstID, name: "Personal", icon: "🏠", ownSignIns: false), work])
            Session.write(now: true, space: Space.firstID, .init(tabs: [], front: nil))
            Session.erase(space: Space.pinsID)
            Session.write(now: true, space: work.id, .init(tabs: ids.enumerated().map { at, id in
                .init(url: "https://rev2.test/\(at)", title: "Tab \(at)", kept: true, id: id)
            }, active: 0))
            Session.settle()
            Session.found(Session.lost)
            try tell()
        }

        func tell(pinsShown: Bool = false) throws {
            let list = Spaces.reading()
            guard list.readable else { return }
            try SyncCenter.tell(.init(collections: [SyncShapes.space, SyncShapes.tab], spaces: list.spaces, rows: list.spaces.map(\.id), pinsShown: pinsShown), into: journal)
        }

        var tabs: Set<String> { Set(journal.living(SyncShapes.tab).map(\.id)) }

        func close() {
            Session.settle()
            for url in World.files + [file] { Rev2LostTabsTests.chmod(url, 0o600) }
            Session.erase(space: work.id)
            Session.erase(space: Space.pinsID)
            Session.relaunched()
            Session.found(Session.lost)
            for name in Rev2LostTabsTests.names("session.") + Rev2LostTabsTests.names("spaces.") where name.contains(".unreadable-") || name.contains(".waiting") || name.contains(".older-") {
                try? FileManager.default.removeItem(at: Store.file(name))
            }
            for url in World.files {
                if let data = kept[url] { try? data.write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
            }
            Spaces.relaunched()
            for (key, value) in zip(keys, had) {
                if let value { Store.settings.set(value, forKey: key) } else { Store.settings.removeObject(forKey: key) }
            }
        }
    }

    fileprivate nonisolated static func chmod(_ url: URL, _ mode: Int) {
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
    fileprivate nonisolated static func names(_ prefix: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: Store.folder.path)) ?? []).filter { $0.hasPrefix(prefix) }
    }
    private func pin(_ n: Int) -> Session.Entry { .init(url: "https://rev2.test/pin/\(n)", title: "Pin \(n)", pin: "P", id: UUID().uuidString) }
    private func ids(_ space: UUID) -> [String] { Session.read(space: space).tabs.compactMap(\.id) }

    /// The first window holds all the shared pins. Their file stops reading,
    /// a second window opens with none, and a site is pinned there.
    @Test func pinningInASecondWindowKeepsTheUnreadPins() throws {
        let world = try World()
        defer { world.close() }
        let pins = (0..<3).map(pin), had = pins.compactMap(\.id)
        Store.settings.set(true, forKey: SharedPins.key)
        Session.write(now: true, space: Space.pinsID, .init(tabs: pins, active: 0))
        Session.settle()
        let a = Browser()
        defer { a.letGo() }
        try #require(a.pinsShared && a.sharedPins?.count == 3)
        try world.tell(pinsShown: true)
        #expect(world.tabs == Set(world.ids + had))
        Session.settle()
        Self.chmod(World.pins, 0)
        let other = UUID()
        let b = Browser(windowID: other)
        defer {
            b.letGo()
            Session.settle()
            for name in Self.names("session-window-\(other.uuidString)") { try? FileManager.default.removeItem(at: Store.file(name)) }
        }
        #expect(b.sharedPins?.isEmpty ?? true)
        let new = Tab(id: UUID(), configuration: Web.configuration(store: Spaces.store(for: Space.firstID)))
        new.restore(url: URL(string: "https://rev2.test/again")!, title: "Again")
        b.prepare(new)
        b.lay(b.tabs + [new])
        b.pin(new)
        b.writePins(now: true)
        // What toldPins does between windows on screen.
        let told = Session.read(space: Space.pinsID)
        a.followPins(told.tabs, pairs: told.pairs ?? [])
        a.writePins(now: true)
        Session.settle()
        Self.chmod(World.pins, 0o600)
        #expect(try JSONDecoder().decode(Session.Shape.self, from: Data(contentsOf: World.pins)).tabs.count == 3, "still whole on disk")
        RowRecovery.retry(windows: [a, b])
        Session.settle()
        let now = Set(try JSONDecoder().decode(Session.Shape.self, from: Data(contentsOf: World.pins)).tabs.compactMap(\.id))
        #expect(now.isSuperset(of: had), "the three pins are still in their file")
        try world.tell(pinsShown: true)
        #expect(world.tabs.isSuperset(of: had), "and were not sent as closed")
    }

    /// Sharing turned off while the pins' file can't be read, in a window
    /// that has them all, on Work.
    @Test func turningSharingOffMeanwhileGivesThePinsOnce() throws {
        let world = try World()
        defer { world.close() }
        let pins = (0..<3).map(pin)
        Store.settings.set(true, forKey: SharedPins.key)
        Store.settings.set(world.work.id.uuidString, forKey: "space.current")
        Session.write(now: true, space: Space.pinsID, .init(tabs: pins, active: 0))
        Session.settle()
        let a = Browser()
        defer { a.letGo() }
        try #require(a.spaceID == world.work.id && a.sharedPins?.count == 3)
        Session.settle()
        Self.chmod(World.pins, 0)
        _ = Session.read(space: Space.pinsID)
        SharedPins.turn(false, in: [a], spacesOn: true)
        Session.settle()
        #expect(ids(world.work.id).count == 6)
        Self.chmod(World.pins, 0o600)
        RowRecovery.retry(windows: [a])
        Session.settle()
        #expect(ids(Space.firstID).isEmpty && ids(world.work.id).count == 6, "personal \(ids(Space.firstID).count), work \(ids(world.work.id).count), pins \(ids(Space.pinsID).count)")
    }

    /// Everything reads: sharing on, no shared pin ever made, so no file of
    /// them. A pair in Personal is separated.
    @Test func aPairSeparatedGoesWithNoSharedPinsFile() throws {
        let world = try World()
        defer { world.close() }
        let two = (0..<2).map { Session.Entry(url: "https://rev2.test/pair/\($0)", title: "Pair", kept: true, id: UUID().uuidString) }
        Session.write(now: true, space: Space.firstID, .init(tabs: two, active: 0, pairs: [.init(first: 0, second: 1, share: 0.5)]))
        try world.tell(pinsShown: true)
        try world.tell(pinsShown: true)
        #expect(world.journal.living(SyncShapes.pair).count == 1)
        Session.write(now: true, space: Space.firstID, .init(tabs: two, active: 0))
        try world.tell(pinsShown: true)
        #expect(world.journal.living(SyncShapes.pair).isEmpty, "separated here, so separated everywhere")
    }

    /// Ordinary work, every file fine: a new space, tabs, closes, relaunch.
    @Test func ordinaryClosesAlwaysGo() throws {
        let world = try World()
        defer { world.close() }
        let made = Space(id: UUID(), name: "Made", icon: "M", ownSignIns: false)
        defer { Session.erase(space: made.id) }
        Spaces.write(Spaces.read() + [made])
        _ = Session.read(space: made.id)
        try world.tell()
        let two = (0..<2).map { Session.Entry(url: "https://rev2.test/made/\($0)", title: "Made", id: UUID().uuidString) }
        Session.write(now: true, space: made.id, .init(tabs: two, active: 0))
        try world.tell()
        #expect(world.tabs.isSuperset(of: two.compactMap(\.id)))
        #expect(!Session.lost.contains(made.id))
        Session.write(now: true, space: made.id, .init(tabs: [two[1]], active: 0))
        try world.tell()
        #expect(!world.tabs.contains(two[0].id!))
        Session.relaunched(); Spaces.relaunched()
        Session.write(now: true, space: made.id, .init(tabs: [], front: nil))
        try world.tell()
        #expect(world.tabs == Set(world.ids))
        #expect(Self.names("session").allSatisfy { !$0.contains("waiting") })
        #expect(Self.names("spaces.") == ["spaces.json"])
    }

    /// A row damaged for good (cut short), not only shut for a while: does
    /// the space ever sync again?
    @Test func aDamagedRowSyncsAgainSomeDay() throws {
        let world = try World()
        defer { world.close() }
        try Data("{\"tabs\":[".utf8).write(to: world.file)
        var last = ""
        for launch in 0..<3 {
            Session.relaunched(); Spaces.relaunched()
            var row = Session.read(space: world.work.id)
            last = UUID().uuidString
            row.tabs.append(.init(url: "https://rev2.test/later/\(launch)", title: "Later", id: last))
            Session.write(now: true, space: world.work.id, row)
            Session.settle()
            RowRecovery.retry(windows: [])
            try world.tell()
        }
        #expect(world.tabs.contains(last), "a tab opened three launches later reaches the other devices")
    }

    /// The list damaged and no row to rebuild it from.
    @Test func aDamagedListIsCopiedAsideOnce() throws {
        let world = try World()
        defer { world.close() }
        try Data("[{".utf8).write(to: World.list)
        try Data("{".utf8).write(to: World.home)
        try Data("{".utf8).write(to: world.file)
        Session.relaunched(); Spaces.relaunched()
        // Other tests' rows would rebuild it.
        let rows = Self.names("session-").filter { $0 != world.file.lastPathComponent }
        let away = Store.folder.appendingPathComponent("rev2-away", isDirectory: true)
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        for name in rows { try? FileManager.default.moveItem(at: Store.file(name), to: away.appendingPathComponent(name)) }
        defer {
            for name in rows { try? FileManager.default.moveItem(at: away.appendingPathComponent(name), to: Store.file(name)) }
            try? FileManager.default.removeItem(at: away)
        }
        Spaces.write(Spaces.read())
        for _ in 0..<20 { _ = Spaces.read() }
        let copies = Self.names("spaces.unreadable-").count
        #expect(copies <= 2, "\(copies) copies after 20 reads")
    }

    /// Two readers, the window and sync's queue, first to a row that has a
    /// file waiting beside it.
    @Test func twoFirstReadersBothSeeWhatWaited() async throws {
        let world = try World()
        defer { world.close() }
        var short = 0
        for round in 0..<150 {
            let id = UUID(), file = Store.file("session-\(id.uuidString).json"), beside = Store.file("session-\(id.uuidString).waiting.json")
            let old = Session.Shape(tabs: (0..<60).map { .init(url: "https://rev2.test/old/\(round)/\($0)", title: "Old", id: UUID().uuidString) }, active: 0)
            let new = Session.Shape(tabs: [.init(url: "https://rev2.test/new/\(round)", title: "New", id: UUID().uuidString)], active: 0)
            try JSONEncoder().encode(old).write(to: file)
            try JSONEncoder().encode(new).write(to: beside)
            async let one = Task.detached { Session.read(space: id).tabs.count }.value
            async let two = Task.detached { Session.read(space: id).tabs.count }.value
            let counts = await [one, two]
            if counts.contains(where: { $0 != 61 }) { short += 1 }
            Session.erase(space: id)
        }
        #expect(short == 0, "\(short) of 150 first reads missed the waiting tab")
    }

    /// A space made while the list couldn't be read, then deleted in the
    /// previous version, which knows nothing of the file beside.
    @Test func aSpaceDeletedInTheOldVersionStaysDeleted() throws {
        let world = try World()
        defer { world.close() }
        Self.chmod(World.list, 0)
        Spaces.write(Spaces.read())
        Self.chmod(World.list, 0o600)
        // 0.67.0: reads the list, deletes Work, saves.
        let left = Spaces.good!.filter { $0.id != world.work.id }
        try JSONEncoder().encode(left).write(to: World.list, options: .atomic)
        Spaces.relaunched()
        #expect(!Spaces.read().contains { $0.id == world.work.id })
    }

    /// The control for the two readers: one after the other sees it, and
    /// what a window that read short then saves takes the waiting tab away.
    @Test(arguments: [false, true]) func aWindowThatReadShortSavesOverWhatWaited(together: Bool) async throws {
        let world = try World()
        defer { world.close() }
        var lost = 0
        for round in 0..<50 {
            let id = UUID(), file = Store.file("session-\(id.uuidString).json"), beside = Store.file("session-\(id.uuidString).waiting.json")
            let new = UUID().uuidString
            try JSONEncoder().encode(Session.Shape(tabs: (0..<60).map { .init(url: "https://rev2.test/old/\(round)/\($0)", title: "Old", id: UUID().uuidString) }, active: 0)).write(to: file)
            try JSONEncoder().encode(Session.Shape(tabs: [.init(url: "https://rev2.test/new", title: "New", id: new)], active: 0)).write(to: beside)
            let sync = Task.detached { Session.read(space: id) }
            if !together { _ = await sync.value }
            let window = Task.detached { Session.read(space: id) }
            let rows = await [sync.value, window.value]
            // The window keeps the row it read; either may have been first.
            let row = rows.min { $0.tabs.count < $1.tabs.count }!
            Session.write(now: true, space: id, whole: true, row)
            Session.settle()
            let disk = try JSONDecoder().decode(Session.Shape.self, from: Data(contentsOf: file)).tabs.compactMap(\.id)
            if !disk.contains(new), Session.waiting(file).isEmpty { lost += 1 }
            Session.erase(space: id)
        }
        #expect(lost == 0, "\(lost) of 50 lost the tab for good")
    }

    /// The same pair in the real window: Personal on sign-ins of its own,
    /// or sharing them, sharing on and no shared pin.
    @Test(arguments: [false, true]) func aPairSeparatedInAWindow(own: Bool) throws {
        let world = try World()
        defer { world.close() }
        Store.settings.set(true, forKey: SharedPins.key)
        var first = Space(id: Space.firstID, name: "Personal", icon: "🏠", ownSignIns: own)
        if own { first.signInWith = UUID() }
        var work = world.work
        if own { work.ownSignIns = true }
        Spaces.write([first, work])
        let two = (0..<2).map { Session.Entry(url: "https://rev2.test/pair/\($0)", title: "Pair", kept: true, id: UUID().uuidString) }
        Session.write(now: true, space: Space.firstID, .init(tabs: two, active: 0, pairs: [.init(first: 0, second: 1, share: 0.5)]))
        Session.settle()
        let a = Browser()
        defer { a.letGo() }
        try #require(a.pinsShared && a.pairs.count == 1)
        a.writeSession(now: true)
        try world.tell(pinsShown: true)
        try world.tell(pinsShown: true)
        #expect(world.journal.living(SyncShapes.pair).count == 1)
        a.pairs = []
        a.writeSession(now: true)
        try world.tell(pinsShown: true)
        #expect(world.journal.living(SyncShapes.pair).isEmpty, "pins file there: \(Session.there(Space.pinsID))")
        // What `back` does next.
        SyncCenter().adopt([SyncShapes.tab, SyncShapes.folder, SyncShapes.pair].flatMap { world.journal.unshown($0) }, from: world.journal)
        Session.settle()
        #expect((Session.read(space: Space.firstID).pairs ?? []).isEmpty, "not side by side again")
    }
}
