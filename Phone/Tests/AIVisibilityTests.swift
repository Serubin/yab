import SwiftUI
import UIKit
import XCTest
@testable import YabPhone

@MainActor
final class AIVisibilityTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var settings: SettingsStore!
    private var window: UIWindow?
    private weak var previousKey: UIWindow?
    private var oldMotion = false

    override func setUp() {
        suiteName = "AIVisibilityTests-\(UUID())"
        defaults = UserDefaults(suiteName: suiteName)!
        settings = SettingsStore(defaults: defaults, supportsOnDeviceAnswers: true)
        oldMotion = Motion.disabled
        Motion.disabled = true
    }

    override func tearDown() {
        window?.isHidden = true; window?.rootViewController = nil; window = nil
        previousKey?.makeKey(); previousKey = nil
        Motion.disabled = oldMotion
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func app() throws -> AppModel {
        AppModel(world: try World.load(named: "mira"), privateLockEnabled: { false }, aiSettings: settings)
    }

    private func actions(_ menu: UIMenu?) -> [UIAction] {
        (menu?.children ?? []).flatMap { element in
            if let action = element as? UIAction { return [action] }
            return actions(element as? UIMenu)
        }
    }

    private func host(_ app: AppModel) throws -> ChromePlusControl {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        previousKey = scene.windows.first(where: \.isKeyWindow)
        let owned = UIWindow(windowScene: scene)
        owned.frame = CGRect(origin: .zero, size: Metrics.screen)
        owned.rootViewController = UIViewController()
        window = owned; owned.makeKeyAndVisible()
        let button = ChromePlusControl(type: .custom)
        button.frame = ChromeGeometry(size: owned.bounds.size, folded: false, hasNow: false).space
        owned.rootViewController!.view.addSubview(button)
        bind(button, app: app)
        return button
    }

    private func bind(_ button: ChromePlusControl, app: AppModel) {
        ChromeNativePlus.bind(button, app: app, owner: ChromePlusOwner(app: app), origin: button.frame,
                              isAccessible: true, scheme: .light)
    }

    func testTheRealPlusMenuHidesChatAndRefusesItsCapturedActionButKeepsBrowserActions() throws {
        let app = try app(), button = try host(app)
        let chat = try XCTUnwrap(actions(button.menu).first { $0.accessibilityIdentifier == "chrome.menu.newchat" })
        settings.aiEnabled = false
        button.sendAction(chat)
        XCTAssertNil(app.surfaces.chat)
        bind(button, app: app)
        let ids = actions(button.menu).compactMap(\.accessibilityIdentifier)
        XCTAssertFalse(ids.contains("chrome.menu.newchat"))
        XCTAssertTrue(ids.contains("chrome.menu.newtab"))
        XCTAssertTrue(ids.contains("chrome.menu.newprivate"))
        XCTAssertTrue(ids.contains("chrome.menu.newfolder"))
        settings.aiEnabled = true
        bind(button, app: app)
        XCTAssertTrue(actions(button.menu).contains { $0.accessibilityIdentifier == "chrome.menu.newchat" })
    }

    func testTheActualPagerPageListPreservesPrivateAndEverySpaceWithoutChats() {
        let spaces = ["personal", "work"]
        XCTAssertEqual(NewTabPager.pages(spaceIDs: spaces, includePrivate: true, aiEnabled: true),
                       [NewTabPager.privatePage, NewTabPager.chatsPage] + spaces)
        XCTAssertEqual(NewTabPager.pages(spaceIDs: spaces, includePrivate: true, aiEnabled: false),
                       [NewTabPager.privatePage] + spaces)
        XCTAssertEqual(NewTabPager.pages(spaceIDs: spaces, includePrivate: false, aiEnabled: false), spaces)
    }

    /// Register 3352: AI off and one space leave one page, no capsule. The
    /// sheet's Settings and dots still stand at the head, and the space's
    /// pins and folders start under them, where they start with two spaces.
    func testOneSpaceWithAIOffKeepsItsPageUnderTheSheetHead() {
        let pages = NewTabPager.pages(spaceIDs: ["geometry-dash"], includePrivate: false, aiEnabled: false)
        XCTAssertEqual(pages.count, 1, "no Chats page, so no capsule")
        let top = SpacePagesCard.capsuleTop + Metrics.NewTab.highest
        let one = SpacePagesCard.head(top: top, capsule: pages.count > 1, sheetHead: true, onlyPrivate: false)
        let two = SpacePagesCard.head(top: top, capsule: true, sheetHead: true, onlyPrivate: false)
        XCTAssertEqual(one, two)
        XCTAssertEqual(one, SpacePagesCard.restHead)
        let settings = SpacePagesCard.headButton(right: false, width: Metrics.screen.width, sides: .zero)
        XCTAssertGreaterThanOrEqual(one, settings.maxY, "the folders start under Settings")
        XCTAssertEqual(SpacePagesCard.head(top: top, capsule: false, sheetHead: false, onlyPrivate: true), top)
    }

    func testRemovingTheCurrentChatsPageRetiresItsIndexAndScrollTargetsSafely() {
        let pager = NewTabPager()
        pager.onChats = true; pager.position = 8.5
        pager.startAt = NewTabPager.chatsPage; pager.jump = NewTabPager.chatsPage
        let pages = NewTabPager.pages(spaceIDs: ["personal", "work"], includePrivate: true, aiEnabled: false)
        XCTAssertEqual(pager.leaveChats(available: pages, ordinarySpace: "work"), "work")
        XCTAssertFalse(pager.onChats)
        XCTAssertEqual(pager.pageIDs, pages)
        XCTAssertEqual(pager.spaceID, "work")
        XCTAssertEqual(pager.position, 2)
        XCTAssertNil(pager.startAt)
        XCTAssertEqual(pager.jump, "work")
        XCTAssertEqual(pager.leaveChats(available: [NewTabPager.privatePage, "personal"], ordinarySpace: "gone"), "personal")
        XCTAssertNil(pager.leaveChats(available: [], ordinarySpace: "gone"))
        XCTAssertEqual(pager.position, 0)
    }

    func testRemovingChatsPreservesTheCurrentPrivateOrOtherOrdinaryPage() {
        let pager = NewTabPager()
        let oldPages = NewTabPager.pages(spaceIDs: ["personal", "work"], includePrivate: true, aiEnabled: true)
        let available = NewTabPager.pages(spaceIDs: ["personal", "work"], includePrivate: true, aiEnabled: false)
        pager.pageIDs = oldPages; pager.position = 0; pager.spaceID = "work"
        XCTAssertEqual(pager.leaveChats(available: available, ordinarySpace: "personal"), NewTabPager.privatePage)
        XCTAssertEqual(pager.position, 0)
        XCTAssertEqual(pager.spaceID, "work", "Private preserves the last ordinary space")
        XCTAssertEqual(pager.jump, NewTabPager.privatePage)
        pager.pageIDs = oldPages; pager.position = 3; pager.jump = nil
        XCTAssertEqual(pager.leaveChats(available: available, ordinarySpace: "personal"), "work")
        XCTAssertEqual(pager.position, 2, "the same page has a new index without Chats")
        pager.pageIDs = []; pager.position = .nan; pager.jump = NewTabPager.privatePage
        XCTAssertEqual(pager.leaveChats(available: available, ordinarySpace: "personal"), NewTabPager.privatePage)
        pager.pageIDs = []; pager.jump = nil; pager.spaceID = "work"
        XCTAssertEqual(pager.leaveChats(available: available, ordinarySpace: "personal"), "work")
    }

    func testTheAISettingDoesNotMoveTheBrowserOutOfPrivate() {
        let world = World(name: "ai-private", space: "personal", spaces: [
            Space(id: "personal", name: "Personal", emoji: "", tint: RGB(238, 233, 226)),
            Space(id: "private", name: "Private", emoji: "", tint: RGB(44, 42, 52), isPrivate: true),
        ], mac: World.Mac(joined: false))
        let app = AppModel(world: world, privateLockEnabled: { false }, aiSettings: settings)
        let pager = NewTabPager.shared
        let oldPages = pager.pageIDs, oldPosition = pager.position, oldSpace = pager.spaceID
        let oldOnChats = pager.onChats, oldJump = pager.jump, oldStart = pager.startAt
        defer {
            pager.pageIDs = oldPages; pager.position = oldPosition; pager.spaceID = oldSpace
            pager.onChats = oldOnChats; pager.jump = oldJump; pager.startAt = oldStart
        }
        pager.pageIDs = [NewTabPager.privatePage, NewTabPager.chatsPage, "personal"]
        pager.position = 0; pager.onChats = false; pager.spaceID = "personal"; pager.jump = nil
        app.browser.showSpace("private")
        XCTAssertEqual(app.browser.spaceID, "private")
        settings.aiEnabled = false
        XCTAssertEqual(app.browser.spaceID, "private")
        XCTAssertEqual(pager.position, 0)
        XCTAssertEqual(pager.jump, NewTabPager.privatePage)
        XCTAssertEqual(pager.spaceID, "personal")
    }

    func testDisabledEntrancesDoNotCreateOrExposeAIAndDoNotEraseHistoryOrDrafts() throws {
        let app = try app()
        let history = app.chats.chats.map(\.id), tabs = app.browser.allTabs.map(\.id)
        app.chatSheet.draft = "Unsent words"
        settings.aiEnabled = false
        let field = app.surfaces.field
        app.enterAsk(); app.pageMenuAsk(); app.pageMenuTask(); app.newChatFromSpaces()
        XCTAssertNil(app.surfaces.chat)
        XCTAssertEqual(app.surfaces.field, field)
        XCTAssertEqual(app.chats.chats.map(\.id), history)
        XCTAssertEqual(app.browser.allTabs.map(\.id), tabs)
        XCTAssertEqual(app.chatSheet.draft, "Unsent words")
        app.enterSearch("ordinary browser search")
        XCTAssertFalse(tabs.contains(try XCTUnwrap(app.browser.tab).id))
    }

    func testAllTabsCanReachItsFirstOrdinarySpaceAfterChatsAreRemoved() throws {
        let app = try app(), stack = TabStack.of(app)
        let spaces = app.browser.spaces.filter { !$0.isPrivate }.map(\.id)
        XCTAssertGreaterThanOrEqual(spaces.count, 2, "the world must offer a real space-to-space turn")
        let first = try XCTUnwrap(spaces.first), last = try XCTUnwrap(spaces.last)
        let tabs = app.browser.allTabs.map(\.id)
        stack.openGallery()
        XCTAssertTrue(stack.showGalleryChats())
        settings.aiEnabled = false
        XCTAssertFalse(stack.galleryOnChats)
        XCTAssertEqual(stack.galleryPages, spaces)
        XCTAssertFalse(stack.showGalleryChats())
        if stack.gallery?.space != last { XCTAssertTrue(stack.selectGallerySpace(last)) }
        XCTAssertTrue(stack.selectGallerySpace(first), "index zero is now an ordinary space, not Chats")
        XCTAssertEqual(stack.gallery?.space, first)
        XCTAssertEqual(app.browser.allTabs.map(\.id), tabs)
    }

    func testADelayedExternalAskCannotReopenAfterOffThenOn() async throws {
        let app = try app()
        Motion.disabled = false
        app.surfaces.openSettings()
        app.enterAsk()
        settings.aiEnabled = false
        settings.aiEnabled = true
        try await Task.sleep(for: .seconds(Motion.fieldClose.duration + 0.15))
        XCTAssertNil(app.surfaces.chat)
        Motion.disabled = true
        app.enterAsk()
        XCTAssertEqual(app.surfaces.chat, .newChat)
    }

    func testADelayedTabAskCannotLandAfterOffThenOn() async throws {
        let app = try app(), tab = try XCTUnwrap(app.browser.tab)
        Motion.disabled = false
        TabHold.ask(tab, app: app)
        await Task.yield()
        settings.aiEnabled = false
        settings.aiEnabled = true
        try await Task.sleep(for: .seconds(Metrics.Column.askDelay + 0.15))
        XCTAssertNil(app.surfaces.field)
        XCTAssertNil(app.surfaces.chat)
    }
}
