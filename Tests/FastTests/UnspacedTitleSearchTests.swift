import Foundation
import SQLite3
import Testing
@testable import Fast

// Titles written without spaces between words (issue 1384): Chinese,
// Japanese and Korean, alone or run together with Latin letters, are found
// by any word in them, in ⌘T's field and in the History place.
@MainActor
struct UnspacedTitleSearchTests {
    private static let now = Date(timeIntervalSince1970: 1_797_800_000)

    private static let titles = [
        ("p1", "项目规划RoadMap"), ("p2", "季度项目规划方案"), ("p3", "東京旅行ガイドTravel"), ("p4", "日本語の勉強方法"),
        ("p5", "서울여행가이드Guide"), ("p6", "한국어 공부 방법"), ("p7", "Swift Concurrency Roadmap"),
    ]

    /// What is typed, and the pages it has to find.
    private static let asked: [(String, [String])] = [
        ("规划", ["p1", "p2"]), ("项目", ["p1", "p2"]), ("方案", ["p2"]), ("规划road", ["p1"]),
        ("roadmap", ["p1", "p7"]), ("road", ["p1", "p7"]),
        ("旅行", ["p3"]), ("ガイド", ["p3"]), ("travel", ["p3"]), ("勉強", ["p4"]),
        ("여행", ["p5"]), ("가이드", ["p5"]), ("guide", ["p5"]), ("공부", ["p6"]), ("방법", ["p6"]),
        // Still by the starts of words, and in the order they were written.
        ("map", []), ("cur", []), ("划项", []), ("行旅", []),
    ]

    private static func key(_ page: String) -> String { "unspaced.invalid/" + page }

    // MARK: ⌘T's field

    private func history() -> History {
        History(Self.titles.map { Visit(url: "https://" + Self.key($0.0), key: Self.key($0.0), title: $0.1, count: 3, last: Self.now) })
    }

    /// The pages offered from what was visited or kept, without the sites
    /// the field knows from the start.
    private func offered(_ history: History, _ typed: String) -> [String] {
        history.suggestions(for: typed, limit: 10, now: Self.now).map(\.key).filter { $0.contains(".invalid/") }
    }

    @Test(arguments: asked) func theFieldFindsAWordInsideATitle(typed: String, pages: [String]) {
        #expect(offered(history(), typed).sorted() == pages.map(Self.key))
    }

    @Test func theFieldTakesEveryWordTyped() {
        #expect(offered(history(), "规划 road") == [Self.key("p1")])
        #expect(offered(history(), "项目 方案") == [Self.key("p2")])
    }

    @Test func aBookmarkIsFoundTheSameWay() {
        let history = History([])
        history.keep(bookmarks: [.site("東京旅行ガイドTravel", URL(string: "https://marked.invalid/tokyo")!)], revision: 1)
        #expect(offered(history, "旅行") == ["marked.invalid/tokyo"])
        #expect(offered(history, "travel") == ["marked.invalid/tokyo"])
    }

    // MARK: the History place

    private static func traces() -> [History.Trace] {
        titles.map { History.Trace(key: key($0.0), title: $0.1, url: URL(string: "https://" + key($0.0))!, last: now, count: 3) }
    }

    private static func scratch() -> (folder: URL, file: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yab-unspaced-\(UUID().uuidString)")
        return (folder, folder.appendingPathComponent("diary.sqlite"))
    }

    @Test func historyFindsAWordInsideATitle() async {
        let place = Self.scratch()
        defer { try? FileManager.default.removeItem(at: place.folder) }
        let diary = Diary.scratch(place.file)
        diary.absorb(Self.traces())
        for (typed, pages) in Self.asked {
            let found = await diary.pages(typed, limit: 10).map(\.key).sorted()
            #expect(found == pages.map(Self.key), "\(typed)")
        }
    }

    @Test func historyKeepsAShortWordBesideALongOne() async {
        #expect(Diary.terms("规划 roadmap") == ["规划", "roadmap"])
        #expect(Diary.terms("猫 video roadmap") == ["猫", "roadmap"])
        #expect(Diary.terms("of roadmap") == ["roadmap"])
        let place = Self.scratch()
        defer { try? FileManager.default.removeItem(at: place.folder) }
        let diary = Diary.scratch(place.file)
        diary.absorb(Self.traces())
        // Every word first, then the pages that say only some of them.
        #expect(await diary.pages("方案 roadmap").isEmpty == false)
        #expect(await diary.pages("规划 roadmap").first?.key == Self.key("p1"))
    }

    @Test func historyStillFindsAWordInAPagesText() async {
        #expect(Diary.match("road") == "\"road\"*")
        #expect(Diary.match("规划") == "(\" 规  划 \"* OR \"规划\"*)")
        let place = Self.scratch()
        defer { try? FileManager.default.removeItem(at: place.folder) }
        let diary = Diary.scratch(place.file)
        diary.absorb(Self.traces())
        diary.read(URL(string: "https://" + Self.key("p7"))!, text: "今天 我们 讨论 并发 模型 的 设计 然后 总结 每个 任务 的 取消 方式 和 结构化 并发 的 好处")
        #expect(await diary.pages("今天 总结", limit: 10).map(\.key) == [Self.key("p7")])
    }

    @Test func aTitleIsStillFoundAsRaycastAsksForIt() async throws {
        let place = Self.scratch()
        defer { try? FileManager.default.removeItem(at: place.folder) }
        let diary = Diary.scratch(place.file)
        diary.absorb(Self.traces())
        _ = await diary.pages("roadmap")
        var db: OpaquePointer?
        try #require(sqlite3_open(place.file.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var found: OpaquePointer?
        try #require(sqlite3_prepare_v2(db, "SELECT key FROM words WHERE words MATCH '\"项目\"*'", -1, &found, nil) == SQLITE_OK)
        defer { sqlite3_finalize(found) }
        try #require(sqlite3_step(found) == SQLITE_ROW)
        #expect(String(cString: sqlite3_column_text(found, 0)) == Self.key("p1"))
    }

    @Test func aWordIsNotMadeAcrossTheTwoFormsOfATitle() async {
        let place = Self.scratch()
        defer { try? FileManager.default.removeItem(at: place.folder) }
        let diary = Diary.scratch(place.file)
        diary.absorb([("q1", "项目 Road"), ("q2", "猫")].map {
            History.Trace(key: Self.key($0.0), title: $0.1, url: URL(string: "https://" + Self.key($0.0))!, last: Self.now, count: 3)
        })
        #expect(await diary.pages("road", limit: 10).map(\.key) == [Self.key("q1")])
        #expect(await diary.pages("猫", limit: 10).map(\.key) == [Self.key("q2")])
        #expect(await diary.pages("road项", limit: 10).isEmpty)
        #expect(await diary.pages("猫猫", limit: 10).isEmpty)
    }

    @Test func titlesWrittenByAnEarlierYabAreFound() async throws {
        let place = Self.scratch()
        defer { try? FileManager.default.removeItem(at: place.folder) }
        let diary = Diary.scratch(place.file)
        diary.absorb(Self.traces())
        _ = await diary.pages("roadmap")
        // Each title whole, and no word of the rewrite in meta.
        var db: OpaquePointer?
        try #require(sqlite3_open(place.file.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, """
        DELETE FROM words;
        INSERT INTO words(key, kind, title, body) SELECT key, 0, title, url FROM pages;
        DELETE FROM meta WHERE k = 'titles';
        """, nil, nil, nil) == SQLITE_OK)

        let reopened = Diary.scratch(place.file)
        #expect(await reopened.pages("规划", limit: 10).map(\.key).sorted() == [Self.key("p1"), Self.key("p2")])
        #expect(await reopened.pages("travel", limit: 10).map(\.key) == [Self.key("p3")])
        #expect(await reopened.pages("공부", limit: 10).map(\.key) == [Self.key("p6")])
        #expect(await reopened.pages("concurrency", limit: 10).map(\.key) == [Self.key("p7")])
        #expect(await reopened.pages("roadmap项", limit: 10).isEmpty)
    }
}
