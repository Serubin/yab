import Foundation
import Testing
import SyncKit
import YabStore
@testable import Fast

/// Found while looking into feedback 3225 and 3425, whose own cause is not
/// proven: a space's row, or the list of spaces, that is
/// there but can't be read was taken for an empty one, saved over, and sent
/// to every device as its tabs closed. Unreadable is not empty: the file
/// stays as it is, sync is told nothing about it, and what was in it comes
/// back once it reads. Everything here is in the test world's folder.
@MainActor
@Suite(.serialized, .spacesListAlone)
struct UnreadableRowTests {
    init() { SyncShapes.register() }

    /// This Mac: Personal, and Work with three tabs, two side by side and
    /// in a folder; its journal told of it all. The files and settings the
    /// test world held are put back after.
    @MainActor private final class World {
        let work = Space(id: UUID(), name: "Work", icon: "W", ownSignIns: false)
        let ids = (0..<3).map { _ in UUID().uuidString }
        let journal: Journal
        private let kept: [URL: Data]
        private let settings: (spaces: Any?, every: Any?)
        private static var files: [URL] {
            ["spaces.json", "session.json", "session-\(Space.pinsID.uuidString).json"].map(Store.file)
        }
        static var list: URL { Store.file("spaces.json") }
        var file: URL { Store.file("session-\(work.id.uuidString).json") }

        init() throws {
            #expect(Store.testing)
            Session.settle()
            kept = Dictionary(uniqueKeysWithValues: World.files.compactMap { url in (try? Data(contentsOf: url)).map { (url, $0) } })
            settings = (Store.settings.object(forKey: "spaces"), Store.settings.object(forKey: SharedPins.key))
            journal = try Journal(path: nil, device: "mac")
            Store.settings.set(true, forKey: "spaces")
            Store.settings.set(false, forKey: SharedPins.key)
            Spaces.write([Space(id: Space.firstID, name: "Personal", icon: "🏠", ownSignIns: false), work])
            Session.write(now: true, space: Space.firstID, .init(tabs: [], front: nil))
            Session.erase(space: Space.pinsID)
            let folder = UUID().uuidString
            Session.write(now: true, space: work.id, .init(tabs: ids.enumerated().map { at, id in
                .init(url: "https://unreadable.test/\(at)", title: "Tab \(at)", kept: true, folder: folder, folderName: "Reading", id: id)
            }, active: 0, pairs: [.init(first: 0, second: 1, share: 0.5)]))
            Session.settle()
            try tell()
        }

        /// A flush of the spaces and rows, as SyncCenter's.
        func tell() throws {
            let spaces = Spaces.read()
            try SyncCenter.tell(.init(collections: [SyncShapes.space, SyncShapes.tab], spaces: spaces, rows: spaces.map(\.id)), into: journal)
        }

        var tabs: Set<String> { Set(journal.living(SyncShapes.tab).map(\.id)) }
        var spaces: Set<String> { Set(journal.living(SyncShapes.space).map(\.id)) }

        func close() {
            Session.settle()
            for url in World.files + [file] {
                UnreadableRowTests.lock(url, false)
                UnreadableRowTests.chmod(url, 0o600)
            }
            Session.erase(space: work.id)
            Session.relaunched()
            Session.found(Session.lost)
            for name in UnreadableRowTests.names(of: file) + World.files.flatMap(UnreadableRowTests.names) where name.contains(".unreadable-") || name.contains(".waiting") || name.contains(".older-") {
                try? FileManager.default.removeItem(at: Store.file(name))
            }
            for url in World.files {
                if let data = kept[url] { try? data.write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
            }
            Spaces.relaunched()
            if let value = settings.spaces { Store.settings.set(value, forKey: "spaces") } else { Store.settings.removeObject(forKey: "spaces") }
            if let value = settings.every { Store.settings.set(value, forKey: SharedPins.key) } else { Store.settings.removeObject(forKey: SharedPins.key) }
        }
    }

    fileprivate nonisolated static func chmod(_ url: URL, _ mode: Int) {
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    /// Reads, and can be neither written nor replaced.
    fileprivate nonisolated static func lock(_ url: URL, _ on: Bool) {
        try? FileManager.default.setAttributes([.immutable: on], ofItemAtPath: url.path)
    }

    fileprivate nonisolated static func names(of file: URL) -> [String] {
        let stem = file.deletingPathExtension().lastPathComponent
        return ((try? FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)) ?? []).filter { $0.hasPrefix(stem) }
    }

    /// Up to eight seconds for what is read again by itself.
    private func soon(_ met: () -> Bool) async throws -> Bool {
        for _ in 0..<80 {
            if met() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return met()
    }

    @Test func aRowThatCantBeReadStaysAndSendsNoRemoval() async throws {
        let world = try World()
        defer { world.close() }
        #expect(world.tabs == Set(world.ids))
        let bytes = try Data(contentsOf: world.file)
        Self.chmod(world.file, 0)
        try world.tell()
        #expect(world.tabs == Set(world.ids), "no tab is removed")
        #expect(world.journal.living(SyncShapes.folder).count == 1, "nor their folder")
        #expect(world.journal.living(SyncShapes.pair).count == 1, "nor their pair")
        #expect(FileManager.default.fileExists(atPath: world.file.path), "the file stays where it is")
        Self.chmod(world.file, 0o600)
        #expect((try? Data(contentsOf: world.file)) == bytes, "and as it is")
        #expect(try await soon { Session.read(space: world.work.id).tabs.compactMap(\.id) == world.ids }, "read again by itself")
        try world.tell()
        #expect(world.tabs == Set(world.ids))
    }

    /// Damaged, not only shut: no removal either. It never reads again, so
    /// its bytes are set aside and its tabs come back from the journal.
    @Test func aRowThatWontDecodeSendsNoRemoval() throws {
        let world = try World()
        defer { world.close() }
        let damaged = Data("{\"tabs\":[{\"url\":".utf8)
        try damaged.write(to: world.file)
        try world.tell()
        #expect(world.tabs == Set(world.ids))
        #expect(kept(damaged, world.file))
    }

    /// What is opened in the space meanwhile is not written over the row,
    /// and is not lost when the row reads again.
    @Test func whatIsWrittenMeanwhileJoinsTheRow() async throws {
        let world = try World()
        defer { world.close() }
        let bytes = try Data(contentsOf: world.file)
        Self.chmod(world.file, 0)
        var row = Session.read(space: world.work.id)
        let new = UUID().uuidString
        row.tabs.append(.init(url: "https://unreadable.test/new", title: "New", id: new))
        Session.write(now: true, space: world.work.id, row)
        Session.settle()
        Self.chmod(world.file, 0o600)
        #expect((try? Data(contentsOf: world.file)) == bytes, "not written over")
        #expect(try await soon { Session.read(space: world.work.id).tabs.compactMap(\.id) == world.ids + [new] })
        try world.tell()
        #expect(world.tabs == Set(world.ids + [new]))
    }

    @Test func aSpacesListThatCantBeReadStaysAndSendsNoRemoval() throws {
        let world = try World()
        defer { world.close() }
        let bytes = try Data(contentsOf: World.list), had = world.spaces
        #expect(had.contains(world.work.id.uuidString))
        Self.chmod(World.list, 0)
        try world.tell()
        #expect(world.spaces == had, "no space is removed")
        #expect(world.tabs == Set(world.ids), "nor its tabs")
        Spaces.write(Spaces.read())
        Self.chmod(World.list, 0o600)
        #expect((try? Data(contentsOf: World.list)) == bytes, "not written over")
        #expect(Spaces.read().contains { $0.id == world.work.id })
        try world.tell()
        #expect(world.spaces == had)
    }

    /// At a launch, with no list read before: Personal stands in for it, and
    /// a flush says nothing of spaces or tabs. A space made meanwhile, and
    /// one that came from another device, are both there once it reads.
    @Test func aLaunchWithoutItsSpacesListTellsSyncNothing() throws {
        let world = try World()
        defer { world.close() }
        let bytes = try Data(contentsOf: World.list), center = SyncCenter()
        Self.chmod(World.list, 0)
        Spaces.good = nil
        #expect(Spaces.read().map(\.id) == [Space.firstID])
        let flush = center.read([SyncShapes.space, SyncShapes.tab])
        #expect(flush.spaces == nil && flush.rows == nil)
        try SyncCenter.tell(flush, into: world.journal)
        #expect(world.spaces.contains(world.work.id.uuidString) && world.tabs == Set(world.ids))
        let made = Space(id: UUID(), name: "Made", icon: "M", ownSignIns: false)
        Spaces.write(Spaces.read() + [made])
        #expect(Spaces.read().contains { $0.id == made.id })
        center.adopt(world.journal.all(SyncShapes.space), from: world.journal)
        #expect(Store.settings.bool(forKey: "sync.spaces.missed"))
        Store.settings.removeObject(forKey: "sync.spaces.missed")
        Self.chmod(World.list, 0o600)
        #expect((try? Data(contentsOf: World.list)) == bytes)
        #expect(Spaces.read().map(\.name) == ["Personal", "Work", "Made"])
        #expect(center.read([SyncShapes.space]).spaces?.count == 3)
    }

    /// The shared pins' file unreadable, Personal deleted: its removal
    /// takes its own tabs, not the pins still sent as its.
    @Test func sharedPinsThatCantBeReadStayWithPersonalGone() throws {
        let world = try World()
        defer { world.close() }
        let pin = UUID().uuidString, pins = Store.file("session-\(Space.pinsID.uuidString).json")
        Session.write(now: true, space: Space.pinsID, .init(tabs: [.init(url: "https://unreadable.test/pin", title: "Pin", pin: "P", id: pin)], active: 0))
        Session.settle()
        Spaces.write([world.work])
        let flush = SyncCenter.Flush(collections: [], spaces: [world.work], rows: [world.work.id], pinsShown: true)
        try SyncCenter.tell(flush, into: world.journal)
        #expect(world.tabs == Set(world.ids + [pin]))
        Self.chmod(pins, 0)
        try SyncCenter.tell(flush, into: world.journal)
        #expect(world.tabs == Set(world.ids + [pin]))
        Self.chmod(pins, 0o600)
        RowRecovery.retry(windows: [])
        try SyncCenter.tell(flush, into: world.journal)
        #expect(world.tabs == Set(world.ids + [pin]))
        Session.write(now: true, space: Space.pinsID, .init(tabs: [], front: nil))
        try SyncCenter.tell(flush, into: world.journal)
        #expect(world.tabs == Set(world.ids), "a pin really taken off goes")
    }

    /// A window that opened on an unreadable row takes its tabs back beside
    /// the one opened since; one that had them all keeps what it closed.
    @Test func aWindowTakesItsRowBack() throws {
        let world = try World()
        defer { world.close() }
        let id = UUID(), file = Store.file("session-window-\(id.uuidString).json")
        defer {
            Session.settle()
            for name in Self.names(of: file) { try? FileManager.default.removeItem(at: Store.file(name)) }
            Store.settings.removeObject(forKey: "window.\(id.uuidString).space")
        }
        Session.write(now: true, window: id, .init(tabs: (0..<3).map {
            .init(url: "https://unreadable.test/window/\($0)", title: "Window \($0)", seen: Date().timeIntervalSince1970, id: UUID().uuidString)
        }, front: nil))
        Session.settle()
        let bytes = try Data(contentsOf: file)
        Self.chmod(file, 0)
        let browser = Browser(windowID: id)
        defer { browser.letGo() }
        #expect(browser.tabs.isEmpty)
        browser.open(URL(string: "https://unreadable.test/window/new")!, foreground: false)
        browser.writeSession(now: true)
        Session.settle()
        RowRecovery.retry(windows: [browser])
        #expect(browser.tabs.count == 1)
        Self.chmod(file, 0o600)
        #expect((try? Data(contentsOf: file)) == bytes)
        RowRecovery.retry(windows: [browser])
        Session.settle()
        let paths = { Session.read(window: id).tabs.compactMap { URL(string: $0.url)?.lastPathComponent } }
        #expect(browser.tabs.count == 4)
        #expect(paths() == ["0", "1", "2", "new"])
        #expect(Self.names(of: file) == [file.lastPathComponent], "nothing left beside it")

        // Unreadable again, the window now has the whole row.
        Self.chmod(file, 0)
        _ = Session.read(window: id)
        browser.close(browser.tabs[0])
        browser.writeSession(now: true)
        Session.settle()
        Self.chmod(file, 0o600)
        RowRecovery.retry(windows: [browser])
        Session.settle()
        #expect(paths() == ["1", "2", "new"])
    }

    /// Another device's tab arrives while the row can't be read.
    @Test func aDeliveryIsNotWrittenOverARowThatCantBeRead() throws {
        let world = try World()
        defer { world.close() }
        let other = try Journal(path: nil, device: "phone")
        _ = try other.receive([SyncShapes.space, SyncShapes.tab, SyncShapes.folder, SyncShapes.pair].flatMap { world.journal.all($0) }.map { ($0, 1) })
        let new = UUID().uuidString
        var fields = try #require(other.record(.init(collection: SyncShapes.tab, id: world.ids[0]))).visible
        fields["url"] = .string("https://unreadable.test/phone")
        try other.change(.init(collection: SyncShapes.tab, id: new), fields)
        let bytes = try Data(contentsOf: world.file)
        Self.chmod(world.file, 0)
        let spaces = Spaces.read().map(\.id)
        let changed = try SyncCenter.receive([(try #require(other.record(.init(collection: SyncShapes.tab, id: new))), 2)], into: world.journal,
                                             localRows: SyncCenter.rows(spaces, pinsShown: false), device: "mac")
        SyncCenter().adopt(changed, from: world.journal)
        Session.settle()
        #expect(world.tabs == Set(world.ids + [new]))
        Self.chmod(world.file, 0o600)
        #expect((try? Data(contentsOf: world.file)) == bytes)
    }

    /// What is really closed or deleted here still goes to every device.
    @Test func aTabClosedAndASpaceDeletedStillGo() throws {
        let world = try World()
        defer { world.close() }
        var row = Session.read(space: world.work.id)
        row.tabs.removeFirst()
        row.pairs = nil
        Session.write(now: true, space: world.work.id, row)
        try world.tell()
        #expect(world.tabs == Set(world.ids.dropFirst()))
        #expect(world.journal.living(SyncShapes.pair).isEmpty)
        // The space deleted, its row unreadable even: deleted is deleted.
        Session.settle()
        Self.chmod(world.file, 0)
        Spaces.write(Spaces.read().filter { $0.id != world.work.id })
        Session.erase(space: world.work.id)
        try world.tell()
        #expect(!world.spaces.contains(world.work.id.uuidString))
        #expect(world.tabs.isEmpty)
        #expect(world.journal.living(SyncShapes.folder).isEmpty)
    }

    // MARK: Rows 0.66.0 to 0.66.2 set aside

    /// A space's row never read in this process, set aside as those did.
    private func aside(live: Session.Shape?, _ body: (UUID, URL, Data) throws -> Void) throws {
        let id = UUID(), file = Store.file("session-\(id.uuidString).json")
        defer {
            Session.settle()
            for name in Self.names(of: file) { try? FileManager.default.removeItem(at: Store.file(name)) }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = Session.Shape(tabs: (0..<4).map { .init(url: "https://aside.test/\($0)", title: "an agent browser \($0)", id: UUID().uuidString) }, active: 2)
        let bytes = try JSONEncoder().encode(old)
        try bytes.write(to: file)
        Store.quarantine(file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        if let live { try JSONEncoder().encode(live).write(to: file) }
        try body(id, file, bytes)
    }

    @Test func aRowSetAsideComesBack() throws {
        try aside(live: nil) { id, _, _ in
            #expect(Session.read(space: id).tabs.map(\.title) == ["an agent browser 0", "an agent browser 1", "an agent browser 2", "an agent browser 3"])
            #expect(Session.read(space: id).active == 2)
        }
        // The empty row the read's own failure had saved is no newer work.
        try aside(live: .init(tabs: [], front: nil)) { id, _, _ in
            #expect(Session.read(space: id).tabs.count == 4)
        }
    }

    @Test func newerWorkWinsOverARowSetAside() throws {
        let newer = Session.Shape(tabs: [.init(url: "https://aside.test/newer", title: "Newer", id: UUID().uuidString)], active: 0)
        try aside(live: newer) { id, file, bytes in
            #expect(Session.read(space: id).tabs.map(\.title) == ["Newer"])
            Session.write(now: true, space: id, .init(tabs: [], front: nil))
            Session.settle()
            #expect(Session.read(space: id).tabs.isEmpty, "closed after it, nothing older returns")
            #expect(Self.names(of: file).contains { (try? Data(contentsOf: Store.file($0))) == bytes }, "the set-aside copy is kept")
        }
    }

    // MARK: Found in review: another device, a relaunch, the disk refusing

    private func phone(_ world: World) throws -> Journal {
        let other = try Journal(path: nil, device: "phone")
        _ = try other.receive([SyncShapes.space, SyncShapes.tab, SyncShapes.folder, SyncShapes.pair].flatMap { world.journal.all($0) }.map { ($0, 1) })
        return other
    }

    private func deliver(_ id: String, from other: Journal, to world: World) throws {
        let record = try #require(other.record(.init(collection: SyncShapes.tab, id: id)))
        let changed = try SyncCenter.receive([(record, 2)], into: world.journal, localRows: SyncCenter.rows(Spaces.read().map(\.id), pinsShown: false), device: "mac")
        SyncCenter().adopt(changed, from: world.journal)
        Session.settle()
    }

    /// As `back` does: a flush, then what the rows never drew.
    private func back(_ world: World) throws {
        RowRecovery.retry(windows: [])
        Session.settle()
        try world.tell()
        SyncCenter().adopt([SyncShapes.tab, SyncShapes.folder, SyncShapes.pair].flatMap { world.journal.unshown($0) }, from: world.journal)
        Session.settle()
        try world.tell()
    }

    private func row(_ space: UUID) -> [String] { Session.read(space: space).tabs.compactMap(\.id) }

    @Test(arguments: [false, true]) func reviewClosedElsewhereMeanwhile(flushed: Bool) throws {
        let world = try World()
        defer { world.close() }
        let other = try phone(world), gone = world.ids[2]
        Self.chmod(world.file, 0)
        try world.tell()
        try other.remove(.init(collection: SyncShapes.tab, id: gone))
        try deliver(gone, from: other, to: world)
        if flushed { try world.tell() }
        Self.chmod(world.file, 0o600)
        try back(world)
        #expect(!world.tabs.contains(gone), "closed on the phone stays closed")
        #expect(row(world.work.id) == Array(world.ids.dropLast()))
    }

    @Test(arguments: [false, true]) func reviewMovedElsewhereMeanwhile(flushed: Bool) throws {
        let world = try World()
        defer { world.close() }
        let other = try phone(world), moved = world.ids[2]
        Self.chmod(world.file, 0)
        try world.tell()
        let key = SyncKit.Record.Key(collection: SyncShapes.tab, id: moved)
        var fields = try #require(other.record(key)).visible
        fields["parent"] = .string(Space.firstID.uuidString)
        fields["folder"] = .null
        try other.change(key, fields)
        try deliver(moved, from: other, to: world)
        #expect(row(Space.firstID) == [moved])
        if flushed { try world.tell() }
        Self.chmod(world.file, 0o600)
        try back(world)
        #expect(world.journal.record(key)?["parent"]?.string == Space.firstID.uuidString, "the move stands")
        #expect(row(Space.firstID) == [moved])
        #expect(row(world.work.id) == Array(world.ids.dropLast()), "in one space only")
    }

    @Test func reviewOpenedElsewhereMeanwhile() throws {
        let world = try World()
        defer { world.close() }
        let other = try phone(world), new = UUID().uuidString
        Self.chmod(world.file, 0)
        try world.tell()
        var fields = try #require(other.record(.init(collection: SyncShapes.tab, id: world.ids[0]))).visible
        fields["url"] = .string("https://unreadable.test/phone")
        fields["folder"] = .null
        try other.change(.init(collection: SyncShapes.tab, id: new), fields)
        try deliver(new, from: other, to: world)
        try world.tell()
        Self.chmod(world.file, 0o600)
        try back(world)
        #expect(world.tabs == Set(world.ids + [new]))
        #expect(Set(row(world.work.id)) == Set(world.ids + [new]))
    }

    /// A window that has the whole row closes one tab and moves another to
    /// Personal; the app quits before the file reads again.
    @Test func reviewWholeRowOverARelaunch() throws {
        let world = try World()
        defer { world.close() }
        var whole = Session.read(space: world.work.id)
        Self.chmod(world.file, 0)
        Session.relaunched()
        #expect(!Session.reading(space: world.work.id).readable)
        let moved = whole.tabs[2]
        whole.tabs = [whole.tabs[0]]
        whole.pairs = nil
        Session.write(now: true, space: world.work.id, whole: true, whole)
        Session.write(now: true, space: Space.firstID, .init(tabs: [moved], front: nil))
        Session.relaunched()
        Self.chmod(world.file, 0o600)
        #expect(row(world.work.id) == [world.ids[0]], "closed and moved tabs do not return")
        #expect(row(Space.firstID) == [world.ids[2]])
    }

    /// The same trouble over the file beside it, as one folder's would be.
    @Test func reviewWaitingFileUnreadableToo() throws {
        let world = try World()
        defer { world.close() }
        let first = UUID().uuidString, second = UUID().uuidString
        let beside = Store.file("session-\(world.work.id.uuidString).waiting.json")
        Self.chmod(world.file, 0)
        Session.relaunched()
        _ = Session.reading(space: world.work.id)
        Session.write(now: true, space: world.work.id, .init(tabs: [.init(url: "https://unreadable.test/a", title: "a", id: first)], front: nil))
        Session.settle()
        #expect(FileManager.default.fileExists(atPath: beside.path))
        Self.chmod(beside, 0)
        Session.relaunched()
        var row = Session.read(space: world.work.id)
        row.tabs.append(.init(url: "https://unreadable.test/b", title: "b", id: second))
        Session.write(now: true, space: world.work.id, row)
        Session.settle()
        Self.chmod(beside, 0o600); Self.chmod(world.file, 0o600)
        Session.relaunched()
        #expect(Set(self.row(world.work.id)) == Set(world.ids + [first, second]), "the first run's tab is kept")
    }

    /// The disk refuses the joined row (its folder can't be written).
    @Test func reviewJoinThatCantBeWritten() throws {
        let world = try World()
        defer { world.close() }
        let new = UUID().uuidString, beside = Store.file("session-\(world.work.id.uuidString).waiting.json")
        Self.chmod(world.file, 0)
        Session.relaunched()
        _ = Session.reading(space: world.work.id)
        Session.write(now: true, space: world.work.id, .init(tabs: [.init(url: "https://unreadable.test/a", title: "a", id: new)], front: nil))
        Session.settle()
        Self.chmod(world.file, 0o600)
        // It reads, and can't be replaced; what lies beside it can go.
        Self.lock(world.file, true)
        RowRecovery.retry(windows: [])
        Session.settle()
        Self.lock(world.file, false)
        Session.relaunched()
        #expect(Set(row(world.work.id)) == Set(world.ids + [new]), "\(FileManager.default.fileExists(atPath: beside.path))")
    }

    /// Quit, crash before the clean-up, and the join done twice.
    @Test func reviewCrashBetweenJoinAndCleanup() throws {
        let world = try World()
        defer { world.close() }
        let new = UUID().uuidString, beside = Store.file("session-\(world.work.id.uuidString).waiting.json")
        Self.chmod(world.file, 0)
        Session.relaunched()
        _ = Session.reading(space: world.work.id)
        Session.write(now: true, space: world.work.id, .init(tabs: [.init(url: "https://unreadable.test/a", title: "a", id: new)], front: nil))
        Session.settle()
        let left = try Data(contentsOf: beside)
        Self.chmod(world.file, 0o600)
        Session.relaunched()
        #expect(Set(row(world.work.id)) == Set(world.ids + [new]))
        try left.write(to: beside)
        Session.relaunched()
        #expect(row(world.work.id).count == 4)
        #expect(!FileManager.default.fileExists(atPath: beside.path))
        try world.tell()
        #expect(world.tabs == Set(world.ids + [new]))
    }

    /// 0.66.2 run in between: it knows nothing of the file beside, reads
    /// the row, closes one tab and saves.
    @Test func reviewDowngradeAndBack() throws {
        let world = try World()
        defer { world.close() }
        let new = UUID().uuidString
        Self.chmod(world.file, 0)
        Session.relaunched()
        _ = Session.reading(space: world.work.id)
        Session.write(now: true, space: world.work.id, .init(tabs: [.init(url: "https://unreadable.test/a", title: "a", id: new)], front: nil))
        Session.relaunched()
        Self.chmod(world.file, 0o600)
        var shape = try JSONDecoder().decode(Session.Shape.self, from: Data(contentsOf: world.file))
        shape.tabs.removeLast()
        try JSONEncoder().encode(shape).write(to: world.file)
        #expect(Set(row(world.work.id)) == Set(world.ids.dropLast() + [new]))
        try world.tell()
        #expect(world.tabs == Set(world.ids.dropLast() + [new]))
    }

    /// The file gone while it was unreadable.
    @Test func reviewFileVanishesMeanwhile() throws {
        let world = try World()
        defer { world.close() }
        Self.chmod(world.file, 0)
        try world.tell()
        try FileManager.default.removeItem(at: world.file)
        try back(world)
        #expect(world.tabs == Set(world.ids), "a file that vanished closed nothing")
    }

    /// Sharing turned off with the shared pins' file unreadable: not handed
    /// back yet, so they are in no row, and nobody closed them.
    @Test func reviewPinsUnreadWithSharingOff() throws {
        let world = try World()
        defer { world.close() }
        let pin = UUID().uuidString, pins = Store.file("session-\(Space.pinsID.uuidString).json")
        Session.write(now: true, space: Space.pinsID, .init(tabs: [.init(url: "https://unreadable.test/pin", title: "Pin", pin: "P", id: pin)], active: 0))
        Session.settle()
        let spaces = Spaces.read()
        try SyncCenter.tell(.init(collections: [], spaces: spaces, rows: spaces.map(\.id), pinsShown: true), into: world.journal)
        #expect(world.tabs == Set(world.ids + [pin]))
        Self.chmod(pins, 0)
        #expect(!SharedPins.handBack(to: Space.firstID))
        try SyncCenter.tell(.init(collections: [], spaces: spaces, rows: spaces.map(\.id), pinsShown: false), into: world.journal)
        #expect(world.tabs == Set(world.ids + [pin]), "a pin nobody closed was sent as closed")
        Self.chmod(pins, 0o600)
    }

    // MARK: The same, further

    private func beside(_ world: World, _ name: String) -> URL { Store.file("session-\(world.work.id.uuidString).\(name).json") }

    /// Moved elsewhere, and Yab quit before the row reads: at the next
    /// launch it simply reads, the tab still in it.
    @Test(arguments: [false, true]) func movedElsewhereOverARelaunch(thenClosed: Bool) throws {
        let world = try World()
        defer { world.close() }
        let other = try phone(world), moved = world.ids[2]
        let key = SyncKit.Record.Key(collection: SyncShapes.tab, id: moved)
        Self.chmod(world.file, 0)
        try world.tell()
        var fields = try #require(other.record(key)).visible
        fields["parent"] = .string(Space.firstID.uuidString)
        fields["folder"] = .null
        try other.change(key, fields)
        try deliver(moved, from: other, to: world)
        try world.tell()
        if thenClosed {
            try other.remove(key)
            let changed = try SyncCenter.receive([(try #require(other.record(key)), 3)], into: world.journal,
                                                 localRows: SyncCenter.rows(Spaces.read().map(\.id), pinsShown: false), device: "mac")
            SyncCenter().adopt(changed, from: world.journal)
            Session.settle()
            try world.tell()
        }
        Session.relaunched()
        Self.chmod(world.file, 0o600)
        try back(world)
        #expect(world.tabs.contains(moved) == !thenClosed)
        #expect(row(Space.firstID) == (thenClosed ? [] : [moved]))
        #expect(row(world.work.id) == Array(world.ids.dropLast()))
        try world.tell()
        #expect(world.tabs.contains(moved) == !thenClosed)
    }

    /// Moved here into a space whose row can't be read: missing from the
    /// row it left, it is not closed.
    @Test func aTabMovedIntoAnUnreadRowIsNotClosed() throws {
        let world = try World()
        defer { world.close() }
        let tab = Session.Entry(url: "https://unreadable.test/moving", title: "Moving", kept: true, id: UUID().uuidString)
        Session.write(now: true, space: Space.firstID, .init(tabs: [tab], active: 0))
        try world.tell()
        #expect(world.tabs == Set(world.ids + [tab.id!]))
        Self.chmod(world.file, 0)
        try world.tell()
        Session.write(now: true, space: Space.firstID, .init(tabs: [], front: nil))
        Session.write(now: true, space: world.work.id, .init(tabs: [tab], active: 0))
        try world.tell()
        #expect(world.tabs == Set(world.ids + [tab.id!]))
        Self.chmod(world.file, 0o600)
        try back(world)
        #expect(Set(row(world.work.id)) == Set(world.ids + [tab.id!]))
        #expect(row(Space.firstID).isEmpty)
        #expect(world.journal.record(.init(collection: SyncShapes.tab, id: tab.id!))?["parent"]?.string == world.work.id.uuidString)
    }

    /// The disk refuses the joined row: nothing is lost in this run either,
    /// and a tab closed after stays closed.
    @Test func aRefusedJoinIsTriedAgain() throws {
        let world = try World()
        defer { world.close() }
        let new = UUID().uuidString
        Self.chmod(world.file, 0)
        Session.relaunched()
        _ = Session.reading(space: world.work.id)
        Session.write(now: true, space: world.work.id, .init(tabs: [.init(url: "https://unreadable.test/a", title: "a", id: new)], front: nil))
        Session.settle()
        Self.chmod(world.file, 0o600)
        Self.lock(world.file, true)
        RowRecovery.retry(windows: [])
        Session.settle()
        #expect(Set(row(world.work.id)) == Set(world.ids + [new]))
        var shape = Session.read(space: world.work.id)
        shape.pairs = nil
        shape.tabs.removeAll { $0.id == world.ids[0] }
        Session.write(now: true, space: world.work.id, shape)
        Session.settle()
        #expect(FileManager.default.fileExists(atPath: beside(world, "waiting").path))
        try world.tell()
        #expect(world.tabs == Set(world.ids), "nothing is told of it yet")
        Self.lock(world.file, false)
        RowRecovery.retry(windows: [])
        Session.settle()
        #expect(!FileManager.default.fileExists(atPath: beside(world, "waiting").path))
        Session.relaunched()
        #expect(Set(row(world.work.id)) == Set(world.ids.dropFirst() + [new]))
        try world.tell()
        #expect(world.tabs == Set(world.ids.dropFirst() + [new]))
    }

    /// The row's file gone at a launch, a tab opened before sync looks.
    @Test func aMissingRowIsDrawnFromTheJournal() throws {
        let world = try World()
        defer { world.close() }
        Session.relaunched()
        try FileManager.default.removeItem(at: world.file)
        let new = UUID().uuidString
        var shape = Session.read(space: world.work.id)
        #expect(shape.tabs.isEmpty)
        shape.tabs.append(.init(url: "https://unreadable.test/new", title: "New", id: new))
        Session.write(now: true, space: world.work.id, shape)
        Session.relaunched()
        try world.tell()
        #expect(world.tabs == Set(world.ids + [new]))
        #expect(world.journal.living(SyncShapes.pair).count == 1 && world.journal.living(SyncShapes.folder).count == 1)
        try back(world)
        #expect(Set(row(world.work.id)) == Set(world.ids + [new]))
        #expect(Session.read(space: world.work.id).pairs?.count == 1)
        #expect(!Session.lost.contains(world.work.id))
        // And what is closed after goes as ever.
        shape = Session.read(space: world.work.id)
        shape.pairs = nil
        shape.tabs.removeAll { $0.id == new }
        Session.write(now: true, space: world.work.id, shape)
        try world.tell()
        #expect(world.tabs == Set(world.ids))
    }

    /// The shared pins' file gone, sharing on: the pins stay, and a tab
    /// closed in Personal goes all the same.
    @Test func missingSharedPinsAreNotClosed() throws {
        let world = try World()
        defer { world.close() }
        let pin = UUID().uuidString, tab = UUID().uuidString, pins = Store.file("session-\(Space.pinsID.uuidString).json")
        Session.write(now: true, space: Space.pinsID, .init(tabs: [.init(url: "https://unreadable.test/pin", title: "Pin", pin: "P", id: pin)], active: 0))
        Session.write(now: true, space: Space.firstID, .init(tabs: [.init(url: "https://unreadable.test/own", title: "Own", kept: true, id: tab)], active: 0))
        Session.settle()
        let flush = SyncCenter.Flush(collections: [], spaces: Spaces.read(), rows: Spaces.read().map(\.id), pinsShown: true)
        try SyncCenter.tell(flush, into: world.journal)
        #expect(world.tabs == Set(world.ids + [pin, tab]))
        try FileManager.default.removeItem(at: pins)
        Session.write(now: true, space: Space.firstID, .init(tabs: [], front: nil))
        try SyncCenter.tell(flush, into: world.journal)
        #expect(world.tabs == Set(world.ids + [pin]))
    }

    /// Sharing off with the pins' file unreadable: once it reads, the pins
    /// are the home row's again, in a window that has it open.
    @Test func leftPinsReturnToAnOpenWindow() throws {
        let world = try World()
        defer { world.close() }
        let current = Store.settings.object(forKey: "space.current")
        defer { if let current { Store.settings.set(current, forKey: "space.current") } else { Store.settings.removeObject(forKey: "space.current") } }
        Store.settings.set(Space.firstID.uuidString, forKey: "space.current")
        let pin = UUID().uuidString, own = UUID().uuidString, pins = Store.file("session-\(Space.pinsID.uuidString).json")
        Session.write(now: true, space: Space.pinsID, .init(tabs: [.init(url: "https://unreadable.test/pin", title: "Pin", pin: "P", id: pin)], active: 0))
        Session.write(now: true, space: Space.firstID, .init(tabs: [.init(url: "https://unreadable.test/own", title: "Own", kept: true, id: own)], active: 0))
        Session.settle()
        let spaces = Spaces.read()
        try SyncCenter.tell(.init(collections: [], spaces: spaces, rows: spaces.map(\.id), pinsShown: true), into: world.journal)
        Self.chmod(pins, 0)
        Session.relaunched()
        let browser = Browser()
        defer { browser.letGo() }
        #expect(browser.tabs.map(\.id.uuidString) == [own])
        try world.tell()
        #expect(world.tabs == Set(world.ids + [pin, own]))
        Self.chmod(pins, 0o600)
        RowRecovery.retry(windows: [browser])
        Session.settle()
        #expect(browser.tabs.map(\.id.uuidString) == [pin, own])
        #expect(browser.tabs.first?.pin != nil)
        #expect(row(Space.pinsID).isEmpty)
        try world.tell()
        #expect(world.tabs == Set(world.ids + [pin, own]))
    }

    /// The home row refused by the disk while the pins are given to it:
    /// they stay in their own file, and come at the next launch.
    @Test func leftPinsStayWhereTheyAreUntilTheHomeRowIsWritten() throws {
        let world = try World()
        defer { world.close() }
        let current = Store.settings.object(forKey: "space.current")
        defer { if let current { Store.settings.set(current, forKey: "space.current") } else { Store.settings.removeObject(forKey: "space.current") } }
        Store.settings.set(Space.firstID.uuidString, forKey: "space.current")
        let pin = UUID().uuidString, own = UUID().uuidString
        let pins = Store.file("session-\(Space.pinsID.uuidString).json"), home = Store.file("session.json")
        Session.write(now: true, space: Space.pinsID, .init(tabs: [.init(url: "https://unreadable.test/pin", title: "Pin", pin: "P", id: pin)], active: 0))
        Session.write(now: true, space: Space.firstID, .init(tabs: [.init(url: "https://unreadable.test/own", title: "Own", kept: true, id: own)], active: 0))
        Session.settle()
        #expect(FileManager.default.fileExists(atPath: home.path))
        let spaces = Spaces.read()
        try SyncCenter.tell(.init(collections: [], spaces: spaces, rows: spaces.map(\.id), pinsShown: true), into: world.journal)
        Self.chmod(pins, 0)
        Session.relaunched()
        let browser = Browser()
        defer { browser.letGo() }
        Self.chmod(pins, 0o600)
        Self.lock(home, true)
        defer { Self.lock(home, false) }
        RowRecovery.retry(windows: [browser])
        Session.settle()
        Session.relaunched()
        #expect(row(Space.firstID) == [own])
        #expect(row(Space.pinsID) == [pin])
        try world.tell()
        #expect(world.tabs == Set(world.ids + [pin, own]))
        Self.lock(home, false)
        #expect(SharedPins.handBack(to: Space.firstID))
        Session.settle()
        #expect(row(Space.firstID) == [pin, own])
        #expect(row(Space.pinsID).isEmpty)
        try world.tell()
        #expect(world.tabs == Set(world.ids + [pin, own]))
    }

    /// The list of spaces: what was written beside it is never written
    /// over unread, and a space deleted meanwhile stays deleted.
    @Test func whatLiesBesideTheSpacesListIsKept() throws {
        let world = try World()
        defer { world.close() }
        let first = Space(id: UUID(), name: "First", icon: "1", ownSignIns: false), second = Space(id: UUID(), name: "Second", icon: "2", ownSignIns: false)
        Self.chmod(World.list, 0)
        Spaces.relaunched()
        Spaces.write(Spaces.read() + [first])
        let beside = Store.file("spaces.waiting.json")
        #expect(FileManager.default.fileExists(atPath: beside.path))
        Self.chmod(beside, 0)
        Spaces.relaunched()
        Spaces.write(Spaces.read() + [second])
        Self.chmod(beside, 0o600); Self.chmod(World.list, 0o600)
        Spaces.relaunched()
        #expect(Spaces.read().map(\.name) == ["Personal", "Work", "First", "Second"])
        #expect(Self.names(of: World.list) == ["spaces.json"])

        Self.chmod(World.list, 0)
        _ = Spaces.read()
        Spaces.write(Spaces.read().filter { $0.id != first.id })
        Spaces.relaunched()
        #expect(!Spaces.read().contains { $0.id == first.id })
        Self.chmod(World.list, 0o600)
        Spaces.relaunched()
        #expect(Spaces.read().map(\.name) == ["Personal", "Work", "Second"])
    }

    // MARK: Damaged for good, and the second review's reasoned ones

    private func kept(_ bytes: Data, _ file: URL) -> Bool {
        Self.names(of: file).contains { $0 != file.lastPathComponent && (try? Data(contentsOf: Store.file($0))) == bytes }
    }

    /// What `RowRecovery.back` has sync do.
    private func drawn(_ world: World) {
        SyncCenter().adopt([SyncShapes.tab, SyncShapes.folder, SyncShapes.pair].flatMap { world.journal.unshown($0) }, from: world.journal)
        Session.settle()
    }

    @Test(arguments: [false, true]) func aDamagedRowIsDrawnFromTheJournal(empty: Bool) throws {
        let world = try World()
        defer { world.close() }
        let damaged = Data(empty ? "".utf8 : "{\"tabs\":[{\"url\":".utf8)
        try damaged.write(to: world.file)
        Session.relaunched()
        #expect(Session.read(space: world.work.id).tabs.isEmpty)
        try world.tell()
        #expect(world.tabs == Set(world.ids))
        drawn(world)
        #expect(Set(row(world.work.id)) == Set(world.ids))
        #expect(Session.read(space: world.work.id).pairs?.count == 1)
        #expect(kept(damaged, world.file))
        #expect(Session.unreadRows.isEmpty)
        // And what is closed after goes, once and for all.
        try world.tell()
        try #require(row(world.work.id).count == 3)
        var shape = Session.read(space: world.work.id)
        shape.pairs = nil
        shape.tabs.removeFirst()
        Session.write(now: true, space: world.work.id, shape)
        try world.tell()
        drawn(world)
        #expect(world.tabs.count == 2 && row(world.work.id).count == 2)
    }

    /// No sync: the space works, over relaunches, and the bytes are there.
    @Test func aDamagedRowWithoutSyncGoesOnEmpty() throws {
        let world = try World()
        defer { world.close() }
        let damaged = Data("{\"tabs\":[".utf8), new = UUID().uuidString
        try damaged.write(to: world.file)
        Session.relaunched()
        var shape = Session.read(space: world.work.id)
        shape.tabs.append(.init(url: "https://unreadable.test/new", title: "New", id: new))
        Session.write(now: true, space: world.work.id, shape)
        Session.relaunched()
        #expect(row(world.work.id) == [new])
        Session.relaunched()
        #expect(row(world.work.id) == [new])
        #expect(kept(damaged, world.file))
        #expect(!Self.names(of: world.file).contains { $0.contains(".waiting") })
    }

    /// The shared pins' file damaged, with sharing on and off.
    @Test(arguments: [true, false]) func damagedSharedPinsAreDrawnAgain(sharing: Bool) throws {
        let world = try World()
        defer { world.close() }
        let pin = UUID().uuidString, pins = Store.file("session-\(Space.pinsID.uuidString).json"), damaged = Data("{\"tabs\":[".utf8)
        Session.write(now: true, space: Space.pinsID, .init(tabs: [.init(url: "https://unreadable.test/pin", title: "Pin", pin: "P", id: pin)], active: 0))
        Session.settle()
        let spaces = Spaces.read()
        func tell(_ shown: Bool) throws { try SyncCenter.tell(.init(collections: [], spaces: spaces, rows: spaces.map(\.id), pinsShown: shown), into: world.journal) }
        try tell(true)
        #expect(world.tabs == Set(world.ids + [pin]))
        try damaged.write(to: pins)
        Session.relaunched()
        Store.settings.set(sharing, forKey: SharedPins.key)
        if !sharing { #expect(!SharedPins.handBack(to: Space.firstID)) }
        for _ in 0..<3 { try tell(sharing) }
        #expect(world.tabs == Set(world.ids + [pin]))
        drawn(world)
        #expect(row(sharing ? Space.pinsID : Space.firstID) == [pin])
        #expect(kept(damaged, pins))
        try tell(sharing)
        #expect(world.tabs == Set(world.ids + [pin]))
        #expect(Session.unreadRows.isEmpty && Session.lost.isEmpty)
        // Taken off after, it goes.
        Session.write(now: true, space: sharing ? Space.pinsID : Space.firstID, .init(tabs: [], active: 0))
        try tell(sharing)
        #expect(world.tabs == Set(world.ids))
    }

    /// Deleted and renamed here while the list can't be read, a space made
    /// on the phone arriving meanwhile.
    @Test func whatIsDoneToSpacesWhileTheListIsUnreadStays() throws {
        let world = try World()
        defer { world.close() }
        let second = Space(id: UUID(), name: "Second", icon: "2", ownSignIns: false)
        defer { Session.erase(space: second.id) }
        Spaces.write(Spaces.read() + [second])
        let center = SyncCenter(), other = try Journal(path: nil, device: "phone")
        func flush() throws { try SyncCenter.tell(center.read([SyncShapes.space, SyncShapes.tab]), into: world.journal) }
        try flush()
        _ = try other.receive(world.journal.all(SyncShapes.space).map { ($0, 1) })
        Self.chmod(World.list, 0)
        _ = Spaces.read()
        var list = Spaces.read().filter { $0.id != world.work.id }
        list[list.firstIndex { $0.id == second.id }!].name = "Renamed"
        Spaces.write(list)
        try flush()
        let key = SyncKit.Record.Key(collection: SyncShapes.space, id: UUID().uuidString)
        var fields = try #require(other.record(.init(collection: SyncShapes.space, id: second.id.uuidString))).visible
        fields["name"] = .string("Phone")
        try other.change(key, fields)
        let changed = try world.journal.receive([(try #require(other.record(key)), 2)])
        center.adopt(changed, from: world.journal)
        #expect(Set(Spaces.read().map(\.name)) == ["Personal", "Renamed", "Phone"])
        Self.chmod(World.list, 0o600)
        Spaces.relaunched()
        if Store.settings.bool(forKey: "sync.spaces.missed") { center.adopt(world.journal.all(SyncShapes.space), from: world.journal) }
        Store.settings.removeObject(forKey: "sync.spaces.missed")
        try flush()
        #expect(Set(Spaces.read().map(\.name)) == ["Personal", "Renamed", "Phone"])
        #expect(Set(world.journal.living(SyncShapes.space).compactMap { $0["name"]?.string }) == ["Personal", "Renamed", "Phone"])
    }

    /// The window and sync's queue mark and clear at once.
    @Test func lossesFromTwoThreadsAreAllKept() throws {
        let world = try World()
        defer { world.close() }
        let lost = (0..<400).map { _ in UUID() }, found = (0..<400).map { _ in UUID() }
        found.forEach(Session.lose)
        DispatchQueue.concurrentPerform(iterations: 400) { at in
            Session.lose(lost[at])
            Session.found([found[at]])
        }
        #expect(Session.lost.isSuperset(of: lost) && Session.lost.isDisjoint(with: found))
        Session.relaunched()
        #expect(Session.lost.isSuperset(of: lost), "over a relaunch")
        Session.found(Set(lost))
    }

    /// Sync reads while a row is being joined: never the bare file.
    @Test func aRowBeingJoinedIsNotReadBare() throws {
        let world = try World()
        defer { world.close() }
        let new = UUID().uuidString, space = world.work.id
        Self.chmod(world.file, 0)
        var shape = Session.read(space: space)
        shape.tabs.append(.init(url: "https://unreadable.test/new", title: "New", id: new))
        Session.write(now: true, space: space, shape)
        Session.settle()
        Self.chmod(world.file, 0o600)
        let row = try #require(Session.unreadRows.first { $0.space == space })
        let saved = try #require(Session.readAgain(row)).shape
        Session.rejoin(row) {
            let seen = Session.reading(space: space)
            #expect(!seen.readable || seen.shape.tabs.count == 4, "read as whole without what waited")
            Session.write(now: true, space: space, SharedPins.recovered(saved, into: shape))
            #expect(Session.reading(space: space).shape.tabs.count == 4 && Session.reading(space: space).readable)
        }
        Session.settle()
        #expect(Self.names(of: world.file) == [world.file.lastPathComponent])
        // Nothing written since: the file is the row, at once.
        Self.chmod(world.file, 0)
        _ = Session.read(space: space)
        Self.chmod(world.file, 0o600)
        RowRecovery.retry(windows: [])
        #expect(Session.reading(space: space).readable && Session.read(space: space).tabs.count == 4)
    }

    /// Personal's own pin, sharing on and no shared pins' file: unpinned
    /// and closed, it goes.
    @Test func aPinOfPersonalsOwnGoes() throws {
        let world = try World()
        defer { world.close() }
        let pin = UUID().uuidString
        Session.write(now: true, space: Space.firstID, .init(tabs: [.init(url: "https://unreadable.test/pin", title: "Pin", pin: "P", id: pin)], active: 0))
        let spaces = Spaces.read()
        func tell() throws { try SyncCenter.tell(.init(collections: [], spaces: spaces, rows: spaces.map(\.id), pinsShown: true), into: world.journal) }
        try tell(); try tell()
        #expect(world.tabs == Set(world.ids + [pin]))
        Session.write(now: true, space: Space.firstID, .init(tabs: [], active: 0))
        try tell()
        #expect(world.tabs == Set(world.ids))
    }
}
