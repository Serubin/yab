import Foundation
import Testing
import SyncKit
import YabStore
@testable import Fast

/// A second reviewer's attempts to break the unreadable rows change.
@MainActor
@Suite(.serialized, .spacesListAlone)
struct Rev3LostTabsTests {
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
            for url in World.files + [file] { Rev3LostTabsTests.chmod(url, 0o600) }
            Session.erase(space: work.id)
            Session.erase(space: Space.pinsID)
            Session.relaunched()
            Session.found(Session.lost)
            for name in Rev3LostTabsTests.names("session.") + Rev3LostTabsTests.names("spaces.") where name.contains(".unreadable-") || name.contains(".waiting") || name.contains(".older-") {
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


    /// Sharing off, never a file of shared pins, as on most Macs in use:
    /// a delivery comes, and a pin of Personal's own is closed right after.
    @Test func aPinClosedRightAfterADeliveryGoes() throws {
        let world = try World()
        defer { world.close() }
        let own = pin(1), work = world.work.id
        Session.write(now: true, space: Space.firstID, .init(tabs: [own], active: 0))
        try world.tell(); try world.tell()
        #expect(world.tabs.contains(own.id!))
        let record = try #require(world.journal.record(.init(collection: SyncShapes.tab, id: world.ids[0])))
        SyncCenter().adopt([record], from: world.journal)
        _ = work
        Session.write(now: true, space: Space.firstID, .init(tabs: [], active: 0))
        try world.tell()
        #expect(!world.tabs.contains(own.id!), "closed here, so closed everywhere")
        try world.tell()
        #expect(!world.tabs.contains(own.id!), "or at the next flush")
    }

    /// Reading 60 rows of 150 tabs for the first time, on the main thread.
    @Test func firstReadsTakeNoLonger() throws {
        let ids = (0..<60).map { _ in UUID() }
        let bytes = try JSONEncoder().encode(Session.Shape(tabs: (0..<150).map { .init(url: "https://rev3.test/\($0)", title: "Tab \($0)", kept: true, id: UUID().uuidString) }, active: 0))
        try FileManager.default.createDirectory(at: Store.folder, withIntermediateDirectories: true)
        for id in ids { try bytes.write(to: Store.file("session-\(id.uuidString).json")) }
        defer { for id in ids { Session.erase(space: id) } }
        let clock = ContinuousClock()
        let one = clock.measure { for id in ids { _ = Session.read(space: id) } }
        let two = clock.measure { for id in ids { _ = Session.read(space: id) } }
        print("REV3 first \(one) again \(two)")
    }

    /// The same bytes a later Yab might write.
    @Test func whatALaterVersionWrites() throws {
        let id = UUID(), file = Store.file("session-\(id.uuidString).json")
        defer { Session.erase(space: id) }
        try Data(#"{"tabs":[{"url":"https://later.test/","title":"T","id":"\#(UUID().uuidString)","later":{"a":1}}],"active":0,"later":[1]}"#.utf8).write(to: file)
        #expect(Session.read(space: id).tabs.count == 1, "fields it doesn't know are no damage")
        try Data(#"{"tabs":[{"url":"https://later.test/","title":"T","kept":"always"}],"active":0}"#.utf8).write(to: file)
        #expect(Session.read(space: id).tabs.isEmpty)
        print("REV3 later:", Self.names("session-\(id.uuidString)").map { $0.dropFirst(44) })
    }

    /// Everything at once from many threads, the main one among them, with
    /// damage, shut files and files beside: it ends, and loses nothing.
    @Test(.timeLimit(.minutes(2))) func manyThreadsNeitherHangNorLose() throws {
        for round in 0..<30 {
            let ids = (0..<8).map { _ in UUID() }, tab = UUID().uuidString, waited = UUID().uuidString
            for (at, id) in ids.enumerated() {
                let stem = "session-\(id.uuidString)"
                let good = try JSONEncoder().encode(Session.Shape(tabs: [.init(url: "https://rev3.test/a", title: "A", id: tab)], active: 0))
                try (at % 4 == 1 ? Data("{".utf8) : good).write(to: Store.file(stem + ".json"))
                if at % 4 != 0 { try JSONEncoder().encode(Session.Shape(tabs: [.init(url: "https://rev3.test/w", title: "W", id: waited)], active: 0)).write(to: Store.file(stem + ".waiting.json")) }
                if at % 4 == 3 { Self.chmod(Store.file(stem + ".json"), 0) }
            }
            DispatchQueue.concurrentPerform(iterations: 96) { n in
                let at = n % 8, id = ids[at]
                let got = Session.reading(space: id).shape.tabs.compactMap(\.id)
                let want: [String] = [[tab], [waited], [tab, waited], [waited]][at % 4]
                #expect(Set(got) == Set(want), "round \(round) kind \(at % 4)")
                if n % 5 == 0 { Session.write(now: true, space: id, Session.read(space: id)) }
                if n % 7 == 0 { Session.lose(id); Session.found([id]) }
            }
            for id in ids { Session.erase(space: id); Session.found([id]) }
        }
    }

    /// 0.67.0 set a row aside that reads now, and the row written after it
    /// is damaged: what sync has of the newer row is not closed by the older.
    @Test func anOlderCopyInPlaceOfADamagedRowClosesNothing() throws {
        let world = try World()
        defer { world.close() }
        let old = Session.Shape(tabs: [.init(url: "https://rev3.test/old", title: "Old", id: UUID().uuidString)], active: 0)
        try JSONEncoder().encode(old).write(to: Store.file("session-\(world.work.id.uuidString).unreadable-100-X.json"))
        try Data("{".utf8).write(to: world.file)
        Session.relaunched()
        try world.tell()
        #expect(world.tabs.isSuperset(of: world.ids))
    }

    /// The notes of what was lost, damaged or shut themselves.
    @Test(arguments: [0, 1, 2]) func theLostNotesThemselves(_ kind: Int) throws {
        let world = try World()
        defer { world.close() }
        let notes = Store.file("lost-rows.json")
        defer { Self.chmod(notes, 0o600); try? FileManager.default.removeItem(at: notes) }
        try Data("{".utf8).write(to: world.file)
        if kind == 1 { try Data("[\"nonsense\"".utf8).write(to: notes) }
        if kind == 2 { try JSONEncoder().encode([UUID()]).write(to: notes); Self.chmod(notes, 0) }
        Session.relaunched()
        #expect(Session.read(space: world.work.id).tabs.isEmpty)
        // A tab opened in it and Yab quit before sync looks.
        let new = UUID().uuidString
        Session.write(now: true, space: world.work.id, .init(tabs: [.init(url: "https://rev3.test/new", title: "New", id: new)], active: 0))
        Session.relaunched()
        try world.tell()
        #expect(world.tabs == Set(world.ids + [new]))
    }

    /// Left by a run without sync, for a row whole again since: joining
    /// later, and closing, is as ever.
    @Test func oldNotesHoldNoCloseBackTwice() throws {
        let world = try World()
        defer { world.close() }
        Session.lose(world.work.id)
        Session.relaunched()
        try world.tell()
        #expect(!Session.lost.contains(world.work.id))
        var row = Session.read(space: world.work.id)
        row.tabs.removeFirst()
        Session.write(now: true, space: world.work.id, row)
        try world.tell()
        #expect(world.tabs == Set(world.ids.dropFirst()))
    }

    /// Damaged with a journal that never heard of the space.
    @Test func aDamagedRowAndAnEmptyJournal() throws {
        let world = try World()
        defer { world.close() }
        let fresh = try Journal(path: nil, device: "mac")
        try Data("{".utf8).write(to: world.file)
        Session.relaunched()
        let list = Spaces.read()
        for _ in 0..<2 { try SyncCenter.tell(.init(collections: [], spaces: list, rows: list.map(\.id)), into: fresh) }
        #expect(fresh.living(SyncShapes.tab).isEmpty && fresh.all(SyncShapes.tab).allSatisfy { $0.alive() })
        // The account's own then come, as at a join.
        let changed = try fresh.receive(world.journal.all(SyncShapes.tab).map { ($0, 1) })
        SyncCenter().adopt(changed, from: fresh)
        Session.settle()
        #expect(Set(ids(world.work.id)) == Set(world.ids))
    }

    /// The list shut in this run, a space closed and one opened, tabs
    /// closed: all of it goes while it is shut, and stays once it reads.
    @Test func aShutListInARunningAppSyncsOn() throws {
        let world = try World()
        defer { world.close() }
        Self.chmod(World.list, 0)
        let made = Space(id: UUID(), name: "Made", icon: "M", ownSignIns: false)
        defer { Session.erase(space: made.id) }
        Spaces.write(Spaces.read() + [made])
        var row = Session.read(space: world.work.id)
        row.tabs.removeFirst()
        Session.write(now: true, space: world.work.id, row)
        try world.tell()
        #expect(world.tabs == Set(world.ids.dropFirst()))
        Self.chmod(World.list, 0o600)
        Spaces.relaunched()
        try world.tell()
        #expect(Spaces.read().map(\.name) == ["Personal", "Work", "Made"])
        #expect(world.journal.living(SyncShapes.space).count == 3 && world.tabs == Set(world.ids.dropFirst()))
    }
}
