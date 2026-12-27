import Foundation
import SyncKit
import XCTest
@testable import YabPhone

/// Observes every real outgoing encrypted push before the memory server can
/// acknowledge or overwrite it. Only this test's generated account key is used.
private final class AISyncPushObserver: Transport, @unchecked Sendable {
    private final class Socket: Line {
        let base: Line
        let owner: AISyncPushObserver
        init(_ base: Line, owner: AISyncPushObserver) { self.base = base; self.owner = owner }
        func send(_ text: String) { owner.observe(text); base.send(text) }
        func close() { base.close() }
    }

    let server: SyncMemoryServer
    let seal: Seal
    private let lock = NSLock()
    private var sent: [SyncSend] = []
    private var failures: [String] = []

    init(server: SyncMemoryServer, seal: Seal) { self.server = server; self.seal = seal }
    func request(_ request: URLRequest, _ done: @escaping (Int?, Data?) -> Void) { server.request(request, done) }
    func open(_ request: URLRequest, received: @escaping (String) -> Void, closed: @escaping (Int?) -> Void) -> Line {
        Socket(server.open(request, received: received, closed: closed), owner: self)
    }
    func snapshot() -> (sends: [SyncSend], failures: [String]) {
        lock.lock(); defer { lock.unlock() }
        return (sent, failures)
    }
    private func observe(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        do {
            guard let message = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                failures.append("Outgoing message is not an object"); return
            }
            guard message["t"] as? String == "push" else { return }
            guard let changes = message["changes"] as? [[String: Any]] else {
                failures.append("Push has no changes"); return
            }
            for change in changes {
                guard let name = change["name"] as? String, let blob = change["blob"] as? String,
                      let bytes = Data(base64Encoded: blob) else {
                    failures.append("Push has an invalid envelope"); continue
                }
                let record = try seal.open(bytes, name: name)
                if record.collection == SyncCollection.send {
                    guard let send = SyncSend(record) else { failures.append("Push has an invalid send"); continue }
                    sent.append(send)
                }
            }
        } catch { failures.append(String(describing: error)) }
    }
}

@MainActor
final class AISyncBoundaryTests: XCTestCase {
    private var folder: URL!
    private var phones: [PhoneSync] = []
    private var macs: [TestMac] = []
    private var apps: [AppModel] = []
    private var suites: [String] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ai-sync-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        apps.forEach { $0.sync.end() }
        phones.forEach { $0.stop() }
        macs.forEach { $0.client.stop() }
        apps = []; phones = []; macs = []
        for name in suites { UserDefaults.standard.removePersistentDomain(forName: name) }
        // Keep owned journals: stop() is asynchronous, not an SQLite close barrier.
    }

    private func until(_ condition: () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func disabled(_ operation: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            guard let failure = error as? PhoneSync.AIWorkFailure, case .disabled = failure else {
                return XCTFail("Expected actual AI admission refusal, got \(error)", file: file, line: line)
            }
        }
    }

    func testEveryLowLevelGeneratorRefusesBeforeWritingAnyJournalRecord() throws {
        let phone = try PhoneSync(seal: .make(), options: .init(folder: folder,
            device: .init(id: "phone", name: "Owned phone", model: "iPhone"), transport: SyncMemoryServer()))
        phones.append(phone)
        phone.aiEnabled = { false }
        let before = phone.journal.pending().map(\.record)
        disabled { _ = try phone.startChat("New request", on: "mac", clientChat: "local") }
        disabled { _ = try phone.say("Followup", in: "a:chat", clientChat: "local") }
        disabled { _ = try phone.sendTaskRecord("Task", on: "mac", origin: .init(space: "space", isPrivate: false)) }
        disabled { _ = try phone.sendReadOnlyTaskRecord("Read", on: "mac", origin: .init(space: "space", isPrivate: false), epoch: UUID().uuidString) }
        XCTAssertEqual(phone.journal.pending().map(\.record), before)
        XCTAssertTrue(phone.journal.all(SyncCollection.send).isEmpty)
        XCTAssertTrue(phone.journal.all(TaskRecords.requestCollection).isEmpty)
        XCTAssertTrue(phone.journal.all(SyncCollection.card).isEmpty)
        XCTAssertTrue(phone.journal.all(SyncCollection.address).isEmpty)
    }

    private func joined() async throws -> (AppModel, TestMac, SettingsStore) {
        let server = SyncMemoryServer(), seal = Seal.make()
        let mac = try TestMac(server: server, seal: seal, id: "mac")
        macs.append(mac)
        mac.client.start()
        let macLive = try await until { mac.client.state == .live }
        XCTAssertTrue(macLive)
        try mac.write(OpenOnMac.capability, "mac", ["device": "mac", "open": 1,
            "chatControl": .number(Double(ChatControl.version)), "chatAgent": .number(Double(ChatAgent.version))])
        for id in ["a:owned", "a:imported", "a:other-phone"] {
            try mac.write(SyncCollection.chat, id, ["device": "mac", "kind": "agent", "title": "Owned fixture",
                "state": "running", "started": .number(Date().timeIntervalSince1970 - 30)])
        }
        let name = "ai-sync-settings-" + UUID().uuidString
        suites.append(name)
        let settings = SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        settings.aiEnabled = true
        let keys = folder.appendingPathComponent("keys")
        try FileManager.default.createDirectory(at: keys, withIntermediateDirectories: true)
        try seal.raw.write(to: keys.appendingPathComponent("key-shared"))
        let world = World(name: "ai-sync", space: "home", spaces: [Space(id: "home", name: "Home", emoji: "", tint: RGB(238, 233, 226))])
        let app = AppModel(world: world, aiSettings: settings)
        apps.append(app)
        app.sync.attach(app, setup: .init(base: URL(string: "https://sync.test")!, keys: .testing(folder: keys),
            folder: folder.appendingPathComponent("journal"), seed: false, makesKey: false,
            deviceName: "Owned phone", transport: server, refreshEvery: 0.2))
        let ready = try await until { app.sync.ready && app.sync.engine?.chat("a:owned") != nil &&
            app.sync.engine?.canOpen(on: "mac") == true }
        XCTAssertTrue(ready)
        return (app, mac, settings)
    }

    func testInjectedAppSettingBlocksRealWritersButKeepsOpenCancelStopAndHistory() async throws {
        let (app, _, settings) = try await joined()
        let phone = try XCTUnwrap(app.sync.engine)
        let sent = try phone.startChat("Enabled control", on: "mac", clientChat: "owned-local")
        XCTAssertEqual(sent.clientDevice, phone.options.device.id)
        XCTAssertEqual(phone.sends().first { $0.id == sent.id }?.state, .waiting)
        settings.aiEnabled = false
        // The app observer may already cancel it synchronously; either route
        // must leave the actual journal terminal, without clearing its history.
        app.sync.disableAI()
        XCTAssertEqual(phone.sends().first { $0.id == sent.id }?.state, .cancelled)
        disabled { _ = try phone.startChat("Blocked", on: "mac", clientChat: "other") }
        disabled { _ = try phone.say("Blocked", in: "a:owned", clientChat: "owned-local") }
        XCTAssertThrowsError(try app.sync.sendQuestion(.init(question: "Blocked", history: []), in: "local"))
        let opened = try phone.open(URL(string: "https://example.test/ordinary-open")!, on: "mac")
        XCTAssertEqual(opened.kind, .open)
        XCTAssertNotNil(try phone.cancel(send: opened.id))
        let stop = try phone.control(.stop, chat: "a:owned")
        XCTAssertEqual(stop.action, .stop)
        XCTAssertNotNil(phone.chat("a:imported"))
        settings.aiEnabled = true
        let again = try phone.startChat("Reenabled control", on: "mac", clientChat: "new-local")
        XCTAssertEqual(again.state, .waiting)
    }

    func testDisableDoesNotCancelForeignOrOpenRequestsOrStopUnassociatedMacWork() async throws {
        let (app, mac, settings) = try await joined()
        let phone = try XCTUnwrap(app.sync.engine)
        let active = try phone.say("Own active turn", in: "a:owned", clientChat: "owned-active")
        let received = try await until { mac.journal.record(.init(collection: SyncCollection.send, id: active.id)) != nil }
        XCTAssertTrue(received)
        try mac.write(SyncCollection.send, active.id, ["state": "taken"])
        let taken = try await until { phone.sends().first { $0.id == active.id }?.state == .taken }
        XCTAssertTrue(taken)
        let opened = try phone.open(URL(string: "https://example.test/open")!, on: "mac")
        let foreignID = UUID().uuidString
        var foreign = SyncSend.fields(device: "mac", chat: "a:other-phone", text: "Other phone's waiting words",
            choice: nil, kind: nil, project: nil, at: Date().timeIntervalSince1970)
        foreign["clientDevice"] = "other-phone"; foreign["clientChat"] = "other-local"
        try mac.write(SyncCollection.send, foreignID, foreign)
        let foreignArrived = try await until { phone.sends().contains { $0.id == foreignID } }
        XCTAssertTrue(foreignArrived)
        let currentHeads = ["a:owned", "a:imported", "a:other-phone"].map {
            phone.journal.record(.init(collection: SyncCollection.chat, id: $0))
        }
        settings.aiEnabled = false
        // Root AppModel observer calls disableAI synchronously for this store.
        // Read actual send records, not outcome counters as a stand-in for work.
        let sends = phone.sends()
        XCTAssertEqual(sends.first { $0.id == foreignID }?.state, .waiting)
        XCTAssertEqual(sends.first { $0.id == opened.id }?.state, .waiting)
        XCTAssertFalse(sends.contains { $0.action == .stop }, "conversation ownership is not current-turn ownership")
        XCTAssertEqual(["a:owned", "a:imported", "a:other-phone"].map {
            phone.journal.record(.init(collection: SyncCollection.chat, id: $0))
        }, currentHeads)
        XCTAssertFalse(sends.contains { $0.action == .stop && $0.chat == "a:imported" })
        XCTAssertFalse(sends.contains { $0.action == .stop && $0.chat == "a:other-phone" })
        XCTAssertNotNil(phone.chat("a:owned"))
        XCTAssertEqual(phone.sends().first { $0.id == active.id }?.state, .taken,
                       "Stop request is not a forged acknowledgement")
    }

    func testSavedOffCancelsRestoredOwnOutboxBeforeAnyWaitingPayloadLeaves() async throws {
        let server = SyncMemoryServer(), seal = Seal.make()
        let transport = AISyncPushObserver(server: server, seal: seal)
        let keysFolder = folder.appendingPathComponent("restart-keys")
        let keys = SyncKeychain.testing(folder: keysFolder)
        keys.keep(seal, share: false)
        let deviceID = try keys.savedDeviceID()
        let journalFolder = folder.appendingPathComponent("restart-journal")
        let ownID = UUID().uuidString, openID = UUID().uuidString, foreignID = UUID().uuidString
        // A previous process left these actual SQLite records without starting
        // its client. Reopening the same journal must apply the saved Off policy.
        do {
            let previous = try PhoneSync(seal: seal, options: .init(folder: journalFolder,
                device: .init(id: deviceID, name: "Owned phone", model: "iPhone"), transport: transport))
            var words = SyncSend.fields(device: "mac", chat: nil, text: "Waiting before restart",
                choice: nil, kind: .agent, project: nil, at: Date().timeIntervalSince1970)
            words["clientDevice"] = .string(deviceID); words["clientChat"] = "own-local"
            try previous.journal.change(.init(collection: SyncCollection.send, id: ownID), words)
            words["clientDevice"] = "other-phone"; words["clientChat"] = "foreign-local"
            try previous.journal.change(.init(collection: SyncCollection.send, id: foreignID), words)
            try previous.journal.change(.init(collection: SyncCollection.send, id: openID),
                OpenOnMac.fields(device: "mac", sender: deviceID,
                    url: URL(string: "https://example.test/restored-open")!, at: Date(), space: nil))
            XCTAssertEqual(previous.sends().first { $0.id == ownID }?.state, .waiting)
            XCTAssertTrue(transport.snapshot().sends.isEmpty, "the fixture has not uploaded anything")
        }
        let name = "ai-sync-restart-settings-" + UUID().uuidString
        suites.append(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        SettingsStore(defaults: defaults).aiEnabled = false
        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.aiEnabled, "saved Off is read by a new settings store")
        let world = World(name: "ai-sync-restart", space: "home", spaces: [Space(id: "home", name: "Home", emoji: "", tint: RGB(238, 233, 226))])
        let app = AppModel(world: world, aiSettings: settings)
        apps.append(app)
        XCTAssertNil(app.sync.engine, "Off precedes engine creation")
        app.sync.attach(app, setup: .init(base: URL(string: "https://sync.test")!, keys: keys,
            folder: journalFolder, seed: false, makesKey: false, deviceName: "Owned phone",
            transport: transport, refreshEvery: 0.2))
        let uploaded = try await until {
            let sent = transport.snapshot().sends
            return app.sync.ready && sent.contains { $0.id == ownID } && sent.contains { $0.id == openID }
                && sent.contains { $0.id == foreignID }
        }
        XCTAssertTrue(uploaded, "the real transport must observe both AI cancellation and ordinary sync")
        let observed = transport.snapshot()
        XCTAssertTrue(observed.failures.isEmpty, "\(observed.failures)")
        let own = observed.sends.filter { $0.id == ownID }
        XCTAssertFalse(own.isEmpty)
        XCTAssertEqual(own.first?.state, .cancelled)
        XCTAssertTrue(own.allSatisfy { $0.state == .cancelled }, "no initial waiting payload may escape before cancellation")
        XCTAssertTrue(observed.sends.contains { $0.id == openID && $0.kind == .open && $0.state == .waiting },
                      "Open on Mac still uploads while AI is Off")
        XCTAssertTrue(observed.sends.contains { $0.id == foreignID && $0.state == .waiting },
                      "another phone's work is not cancelled")
        XCTAssertEqual(app.sync.engine?.sends().first { $0.id == ownID }?.state, .cancelled)
    }

}
