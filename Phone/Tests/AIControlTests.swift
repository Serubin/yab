import XCTest
@testable import YabPhone

@MainActor
final class AIControlTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: SettingsStore!

    override func setUp() {
        suite = "AIControlTests-\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        settings = SettingsStore(defaults: defaults, supportsOnDeviceAnswers: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testTheSwitchPersistsWithoutChangingProviderOrFieldChoices() throws {
        settings.agent = .chatGPT
        settings.pageAnswers = .mac
        settings.offersAsk = true
        settings.offersTask = false
        XCTAssertTrue(settings.aiEnabled)
        let generation = settings.aiGeneration
        let content = SettingsContent(store: settings, context: SettingsContext(hasMac: false))
        let row = try XCTUnwrap(content.sections(.ai).flatMap(\.rows).first { $0.id == "ai.enabled" })
        guard case let .toggle(binding) = row.kind else { return XCTFail("AI must have a native switch") }
        binding.wrappedValue = false
        XCTAssertNotEqual(settings.aiGeneration, generation)
        XCTAssertEqual(content.sections(.ai).map(\.id), ["ai.enabled"])
        XCTAssertEqual(content.sections(.search).map(\.id), ["search"], "AI field choices are hidden, while normal search remains")
        XCTAssertTrue(SettingsIndex.matches("disable ai", content: content).contains { $0.page == .ai })
        let reopened = SettingsStore(defaults: defaults)
        XCTAssertFalse(reopened.aiEnabled)
        XCTAssertEqual(reopened.agent, .chatGPT)
        XCTAssertEqual(reopened.pageAnswers, .mac)
        XCTAssertTrue(reopened.offersAsk)
        XCTAssertFalse(reopened.offersTask)
        binding.wrappedValue = true
        XCTAssertTrue(SettingsStore(defaults: defaults).aiEnabled)
        XCTAssertTrue(content.sections(.ai).flatMap(\.rows).contains { $0.id == "aboutPage" })
    }

    private func app() throws -> AppModel {
        let app = AppModel(world: try World.load(named: "mira"), aiSettings: settings)
        app.chatSheet.answerers.pageAnswers = { self.settings.pageAnswers }
        return app
    }

    func testOffBlocksDirectEntryAndStaleFieldActionsButKeepsBrowsingAndHistory() throws {
        let app = try app()
        let history = app.chats.chats.map(\.id)
        let tabs = app.browser.allTabs.map(\.id)
        settings.aiEnabled = false
        app.ask("summarize", page: app.browser.tab)
        app.newChat(focus: false)
        app.loadIdeas()
        app.field.typed("why is the sky blue?")
        XCTAssertFalse(app.fieldRows.contains { $0.action == .ask || $0.action == .task })
        XCTAssertTrue(app.fieldRows.contains { $0.action == .search })
        app.choose(WordRow(action: .ask, icon: .magnifier, title: "Ask", subtitle: "", key: .search, group: .web))
        XCTAssertNil(app.taskDesk.send(words: "book a flight to lisbon"))
        XCTAssertEqual(app.chats.chats.map(\.id), history)
        XCTAssertEqual(app.browser.allTabs.map(\.id), tabs)
        XCTAssertTrue(app.chatSheet.ideas.isEmpty)
        XCTAssertFalse(app.chatSheet.shown)
        settings.aiEnabled = true
        app.newChat(focus: false)
        XCTAssertNotNil(app.chatSheet.chatID)
    }

    private final class DelayedDevice: ChatBackend {
        let who = Chat.Answerer.iphone
        var isAvailable = true
        var entered: (() -> Void)?
        var continuation: CheckedContinuation<String, Never>?
        func answer(_ context: AskContext) async throws -> String {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                entered?()
            }
        }
    }

    func testOffThenOnNeverLandsAnOldUncooperativeModelAnswer() async throws {
        let app = try app(), device = DelayedDevice()
        let entered = expectation(description: "the actual local answer is suspended")
        device.entered = { entered.fulfill() }
        app.chatSheet.answerers.device = device
        let page = try XCTUnwrap(app.browser.tab)
        app.ask("Summarize this page", page: page)
        let id = try XCTUnwrap(app.chatSheet.chatID)
        await fulfillment(of: [entered], timeout: 3)
        let continuation = try XCTUnwrap(device.continuation)
        settings.aiEnabled = false
        XCTAssertFalse(app.chats.chat(id)?.messages.contains { $0.role == .typing || $0.role == .wait } == true)
        settings.aiEnabled = true
        continuation.resume(returning: "Late answer must not land")
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(app.chats.chat(id)?.messages.contains { $0.role == .answer } == true)
        XCTAssertTrue(app.chats.chat(id)?.messages.contains { $0.role == .you } == true)
    }
}
