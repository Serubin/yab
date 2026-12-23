import Foundation

// `yab tabs`: the open tabs of the space on screen, listed and closed. A
// close is the native_apply tool's tabs.close, so its refusals (pinned, kept,
// an agent's, one in use) and the ⌘Z that brings the tabs back are the tool's.

enum CliTabs {
    enum Call: Equatable {
        case list(words: String, json: Bool)
        case close(ids: [String], pinned: Bool, json: Bool)
    }

    static let usage = """
    usage: \(AgentSetup.command) tabs [list [WORDS]] [--json]
           \(AgentSetup.command) tabs close ID... [--pinned] [--json]
    IDs come from the list. --pinned also puts pinned and kept tabs to sleep in their places, as ⌘W does.
    exit: 0 done · 1 refused or failed · 2 usage
    """

    /// A tab's id as the list prints it (8 hex digits), or whole.
    static func tabID(_ word: String) -> String? {
        if word.count == 8, word.allSatisfy(\.isHexDigit) { return word.lowercased() }
        return UUID(uuidString: word)?.uuidString
    }

    /// Whether `yab tabs …` is this command; "yab tabs close the old ones" is a task.
    static func fits(_ words: [String]) -> Bool {
        if words.contains(where: { $0 == "-h" || $0 == "--help" }) { return true }
        let plain = words.filter { !["--json", "--pinned"].contains($0) }
        switch plain.first?.lowercased() {
        case nil, "list": return true
        case "close": return plain.dropFirst().allSatisfy { tabID($0) != nil }
        default: return false
        }
    }

    static func parse(_ words: [String]) -> Call? {
        let json = words.contains("--json"), pinned = words.contains("--pinned")
        let plain = words.filter { !["--json", "--pinned"].contains($0) }
        guard !plain.contains(where: { $0.hasPrefix("-") }) else { return nil }
        switch plain.first?.lowercased() {
        case nil, "list": return pinned ? nil : .list(words: plain.dropFirst().joined(separator: " "), json: json)
        case "close":
            var seen = Set<String>()
            let ids = plain.dropFirst().compactMap(tabID).filter { seen.insert($0).inserted }
            guard !ids.isEmpty, plain.dropFirst().allSatisfy({ tabID($0) != nil }) else { return nil }
            return .close(ids: ids, pinned: pinned, json: json)
        default: return nil
        }
    }

    static func line(_ tab: [String: Any]) -> String {
        let id = String((tab["id"] as? String ?? "").prefix(8)).lowercased()
        let host = (tab["url"] as? String).flatMap(URL.init(string:))?.host() ?? ""
        let marks = [("agentTab", "agent's"), ("pinned", "pinned"), ("kept", "kept"), ("active", "in front")]
            .filter { tab[$0.0] as? Bool == true }.map(\.1)
        return ([id, tab["title"] as? String ?? "", host].filter { !$0.isEmpty } + (marks.isEmpty ? [] : ["[" + marks.joined(separator: ", ") + "]"])).joined(separator: "  ")
    }

    static func run(_ args: [String]) -> Never {
        let words = Cli.unsocketed(args)
        if words.contains("-h") || words.contains("--help") { print(usage); exit(0) }
        guard let call = parse(words) else { stop(usage, code: 2) }
        // Failures end the process only after the session is let go.
        let end = Mcp.within(args) { () -> (said: String, code: Int32) in
            do {
                switch call {
                case .list(let query, let json): return (try list(query, json: json), 0)
                case .close(let ids, let pinned, let json): return try close(ids, pinned: pinned, json: json)
                }
            } catch { return (error.localizedDescription, 1) }
        }
        guard end.code == 0 else { stop(end.said, code: end.code) }
        print(end.said)
        exit(0)
    }

    private static func stop(_ words: String, code: Int32) -> Never {
        FileHandle.standardError.write(Data((words + "\n").utf8))
        exit(code)
    }

    private static func ask(_ tool: String, _ input: [String: Any]) throws -> [String: Any] {
        let result = Mcp.call(tool, input)
        guard result["isError"] as? Bool != true, let got = CliSettings.native(result) else {
            let words = CliExec.words(result)
            throw CliSettings.Failure(message: CliSettings.native(result)?["error"] as? String ?? (words.isEmpty ? "\(Brand.name) didn't answer." : words))
        }
        return got
    }

    private static func encoded(_ object: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private static func list(_ query: String, json: Bool) throws -> String {
        var tabs: [[String: Any]] = []
        while true {
            let got = try ask("native_context", ["offset": tabs.count, "limit": 50])
            let page = got["tabs"] as? [[String: Any]] ?? []
            tabs += page
            guard got["hasMoreTabs"] as? Bool == true, !page.isEmpty else { break }
        }
        // Only what is in the row on screen: what `tabs close` can take.
        tabs = tabs.filter { $0["visible"] as? Bool != false }
        if !query.isEmpty { tabs = tabs.filter { line($0).localizedCaseInsensitiveContains(query) } }
        if json { return encoded(["tabs": tabs]) }
        return tabs.isEmpty ? (query.isEmpty ? "No open tabs." : "No open tab matches “\(query)”.") : tabs.map(line).joined(separator: "\n")
    }

    private static func close(_ ids: [String], pinned: Bool, json: Bool) throws -> (String, Int32) {
        let space = try ask("native_context", ["limit": 1])["activeSpaceId"] as? String ?? ""
        var closed = 0, rested = 0, operations: [String] = []
        /// What went before a batch that failed: said with the reason.
        func soFar() -> String {
            var words = closed == 0 ? "" : "Closed \(closed == 1 ? "1 tab" : "\(closed) tabs"). ⌘Z in \(Brand.name) brings \(closed == 1 ? "it" : "them") back."
            if rested > 0 { words += (words.isEmpty ? "" : " ") + "Put \(rested == 1 ? "1 pinned or kept tab" : "\(rested) pinned or kept tabs") to sleep." }
            return words
        }
        // The tool's own limit for one call.
        let most = 50
        for start in stride(from: 0, to: ids.count, by: most) {
            do {
                let got = try ask("native_apply", ["action": "tabs.close", "target": ["kind": "space", "id": space], "requestId": UUID().uuidString,
                                                   "arguments": ["tabs": Array(ids[start..<min(start + most, ids.count)]), "includePinned": pinned] as [String: Any]])
                guard got["status"] as? String == "verified" else {
                    throw CliSettings.Failure(message: got["error"] as? String ?? "The tabs were not closed.")
                }
                closed += (got["closed"] as? NSNumber)?.intValue ?? 0
                rested += (got["putDown"] as? NSNumber)?.intValue ?? 0
                if let id = got["operationId"] as? String { operations.append(id) }
            } catch {
                return ([soFar(), error.localizedDescription].filter { !$0.isEmpty }.joined(separator: "\n"), 1)
            }
        }
        return (json ? encoded(["closed": closed, "putDown": rested, "operations": operations]) : soFar(), 0)
    }
}
