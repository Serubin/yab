import Foundation

/// Names are words, rather than arbitrary substrings of a title or URL path.
enum SavedPageMatch {
    static func matches(_ text: String, title: String, url: URL?) -> Bool {
        let words = Wording.split(text.lowercased())
        guard !words.isEmpty else { return false }
        return matches(words, names: names(title: title, url: url))
    }

    static func names(title: String, url: URL?) -> [Substring] {
        Wording.split(title.lowercased()) + Wording.split(url?.host()?.lowercased() ?? "")
    }

    static func matches(_ words: [Substring], names: [Substring]) -> Bool {
        words.allSatisfy { word in names.contains { $0.hasPrefix(word) } }
    }

    /// A bookmark's row and the names it is found by.
    struct Saved {
        let row: Suggestion
        let names: [Substring]
    }

    /// Every bookmarked page, in the tree's order. Two of one address both
    /// stay: the words may find only the second.
    static func saved(_ nodes: [Bookmark]) -> [Saved] {
        nodes.flatMap { node -> [Saved] in
            let inside = node.children.map(saved) ?? []
            guard let address = node.url, let url = URL(string: address), Bookmark.keepable(url) else { return inside }
            let row = Suggestion(key: History.key(for: url), title: node.title, url: url, kind: .visited, bookmarked: true)
            return inside + [Saved(row: row, names: names(title: node.title, url: url))]
        }
    }
}

extension Browser {
    /// Saved names get their own pass so a frequent history entry cannot
    /// crowd a bookmark out of the history provider's limited result set.
    func savedPageRows(matching text: String) -> [Suggestion] {
        let words = Wording.split(text.lowercased())
        guard !words.isEmpty else { return [] }
        var seen = Set<String>()
        return bookmarks.saved.filter {
            SavedPageMatch.matches(words, names: $0.names) && seen.insert($0.row.key).inserted
        }.map(\.row)
    }
}
