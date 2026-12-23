import Testing
@testable import Fast

struct CliTabsTests {
    @Test func tabsIsACommandOnlyWhenItReadsAsOne() {
        for args in [["tabs"], ["tabs", "--json"], ["tabs", "list", "youtube"], ["tabs", "close", "1a2b3c4d", "--pinned"], ["tabs", "close"], ["tabs", "--help"]] {
            #expect(Cli.command(args) == "tabs", "\(args)")
        }
        for args in [["tabs", "close", "the", "old", "ones"], ["tabs", "I", "forgot"], ["close", "my", "youtube", "tabs"]] {
            #expect(Cli.command(args) != "tabs", "\(args)")
        }
    }

    @Test func closeTakesIdsOnceAndNothingElse() {
        let whole = "0E1D2C3B-0000-4000-8000-000000000001"
        #expect(CliTabs.parse(["close", "1A2B3C4D", "1a2b3c4d", whole.lowercased()]) == .close(ids: ["1a2b3c4d", whole], pinned: false, json: false))
        #expect(CliTabs.parse(["close", "1a2b3c4d", "--pinned", "--json"]) == .close(ids: ["1a2b3c4d"], pinned: true, json: true))
        #expect(CliTabs.parse([]) == .list(words: "", json: false))
        #expect(CliTabs.parse(["list", "you", "tube"]) == .list(words: "you tube", json: false))
        for words in [["close"], ["close", "youtube"], ["close", "1a2b3c4d", "--all"], ["list", "--pinned"]] { #expect(CliTabs.parse(words) == nil, "\(words)") }
    }

    @Test func everyEditTakesAnIdAndWhatChanges() {
        #expect(Cli.command(["every", "edit", "ab12c", "--when", "daily 9:00"]) == "every")
        #expect(Cli.routineEdit(["ab12c", "--when", "daily 9:00", "--name", "News"]) == ["id": "ab12c", "when": "daily 9:00", "title": "News"])
        #expect(Cli.routineEdit(["ab12c", "--task", "Read the news"]) == ["id": "ab12c", "prompt": "Read the news"])
        for words in [[], ["ab12c"], ["ab12c", "--when"], ["ab12c", "--at", "9:00"], ["--when", "daily 9:00", "x"], ["ab12c", "--when", "a", "--when", "b"]] {
            #expect(Cli.routineEdit(words) == nil, "\(words)")
        }
    }
}
