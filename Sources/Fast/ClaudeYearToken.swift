import Foundation

// Claude signed in for a year: `claude setup-token`, run by Yab.
//
// The ordinary sign-in (`claude auth login`) lasts hours and is renewed with
// a refresh token that works once. Every Claude on the Mac shares it, so one
// stopped in the middle of a renewal, or two renewing at once, signs the
// person out (reports 3331, 3311). The year's token is never renewed.
//
// The CLI does the whole sign-in and shows the token once, on its screen; it
// needs a terminal to draw on (TerminalEnd). Yab reads it there, keeps it in
// this Mac's keychain (AgentKey) and hands it to Claude Code alone, as
// CLAUDE_CODE_OAUTH_TOKEN. It is never logged, synced or put in a file.
enum ClaudeYearToken {
    static let command = ["setup-token"]
    /// How long the CLI has to open its page before the ordinary sign-in
    /// is tried instead: an old copy or an organization's policy has none.
    static let opens: TimeInterval = 25

    /// Its keychain item, beside the API keys', by the account's id.
    static func item(_ account: String) -> String { "token." + account }

    /// The token on the CLI's screen: the longest one, since a terminal's
    /// text can be read while a line is still being drawn.
    static func token(in screen: String) -> String? {
        let plain = screen
            .replacingOccurrences(of: #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\x1B\[[0-9;?<>=]*[A-Za-z]"#, with: " ", options: .regularExpression)
        var found: String?
        var rest = plain[...]
        while let at = rest.range(of: #"sk-ant-oat[0-9]{2}-[A-Za-z0-9_-]{20,}"#, options: .regularExpression) {
            if at.upperBound > at.lowerBound, rest[at].count > (found?.count ?? 0) { found = String(rest[at]) }
            rest = rest[at.upperBound...]
        }
        return found
    }

    /// The CLI's environment as it signs in: no token or key it already
    /// has, which it would stop to ask about.
    static func environment(_ env: [String: String]) -> [String: String] {
        var env = env
        env[Shell.claudeToken] = nil
        env[AgentKey.anthropic] = nil
        env["TERM"] = "xterm-256color"
        return env
    }
}

/// A terminal with nobody at it, for a CLI that draws its sign-in on one.
/// Wide, so a token is never broken over two lines.
final class TerminalEnd: @unchecked Sendable {
    private let ours: Int32
    private let theirs: Int32
    private let queue = DispatchQueue(label: "yab.sign-in.terminal")
    private var source: DispatchSourceRead?
    private var closed = false

    init?(columns: UInt16 = 400, rows: UInt16 = 50) {
        var ours: Int32 = -1, theirs: Int32 = -1
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&ours, &theirs, nil, nil, &size) == 0 else { return nil }
        _ = fcntl(ours, F_SETFD, FD_CLOEXEC)
        _ = fcntl(theirs, F_SETFD, FD_CLOEXEC)
        _ = fcntl(ours, F_SETFL, fcntl(ours, F_GETFL) | O_NONBLOCK)
        self.ours = ours
        self.theirs = theirs
    }

    /// The CLI's three streams. Yab's copy of its end stays open until
    /// `finish`, so what it drew last is still there once it has gone.
    func attach(_ process: Process) {
        let end = FileHandle(fileDescriptor: theirs, closeOnDealloc: false)
        process.standardInput = end
        process.standardOutput = end
        process.standardError = end
    }

    func read(_ heard: @escaping @Sendable (String) -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: ours, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            let text = self.drain()
            if !text.isEmpty { heard(text) }
        }
        self.source = source
        source.resume()
    }

    private func drain() -> String {
        var all = Data()
        var bytes = [UInt8](repeating: 0, count: 16384)
        while true {
            let count = Darwin.read(ours, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            all.append(contentsOf: bytes.prefix(count))
        }
        return String(decoding: all, as: UTF8.self)
    }

    /// What was still unread; then both ends go. Whoever made it calls this.
    @discardableResult
    func finish() -> String {
        queue.sync {
            guard !closed else { return "" }
            let rest = drain()
            closed = true
            if let source {
                let ours = ours
                source.setCancelHandler { Darwin.close(ours) }
                source.cancel()
            } else { Darwin.close(ours) }
            Darwin.close(theirs)
            return rest
        }
    }
}
