import Foundation
import Testing
@testable import Fast

/// Claude signed in for a year (ClaudeYearToken.swift).
@MainActor
struct ClaudeYearTokenTests {
    private let made = "sk-ant-oat01-" + String(repeating: "Ab_c-9", count: 15)

    private func accounts(_ usual: PlanAccount, extras: [PlanAccount] = []) throws -> (PlanAccounts, UserDefaults, String) {
        let name = "dev.serafim.fast.test.year." + UUID().uuidString
        let settings = UserDefaults(suiteName: name)!
        settings.set(try JSONEncoder().encode([usual.cli: usual]), forKey: "plans.usual")
        settings.set(try JSONEncoder().encode(extras), forKey: "plans.accounts")
        return (PlanAccounts(settings: settings), settings, name)
    }

    @Test func theTokenIsReadOffADrawnScreen() {
        let screen = "\u{1B}[2J\u{1B}[32mcreated\u{1B}[39m\r\n\u{1B}[33m\(made)\u{1B}[39m\r\nStore\u{1B}[1Cthis token securely.\r\nexport CLAUDE_CODE_OAUTH_TOKEN=<token>"
        #expect(ClaudeYearToken.token(in: screen) == made)
        // Drawn in part first, then whole.
        #expect(ClaudeYearToken.token(in: made.prefix(50) + "\u{1B}[H" + screen) == made)
        #expect(ClaudeYearToken.token(in: "https://claude.ai/oauth/authorize?code=true") == nil)
    }

    @Test func aCLIDrawsOnItsTerminalAndItsLastWordsAreKept() async throws {
        let terminal = try #require(TerminalEnd())
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "test -t 0 && test -t 1 && stty size && printf '%s\\n' \"$SAID\""]
        process.environment = ["PATH": "/usr/bin:/bin", "SAID": made]
        terminal.attach(process)
        try process.run()
        process.waitUntilExit()
        let said = terminal.finish()
        #expect(said.contains("50 400"))
        #expect(ClaudeYearToken.token(in: said) == made)
        #expect(terminal.finish().isEmpty)
    }

    @Test func aYearsSignInTakesTheSlotItWasAskedFor() async throws {
        let old = PlanAccount(id: "claude", cli: "claude", email: "old@example.com", plan: "max")
        let (accounts, settings, name) = try accounts(old)
        defer { settings.removePersistentDomain(forName: name) }
        accounts.lostSignIn("claude", cli: "claude")
        var fresh = PlanAccount(id: "claude.login", cli: "claude", home: "/test/new")
        accounts.took(made, &fresh)
        let accepted = accounts.acceptSignIn(fresh, replacing: "claude")
        #expect(accepted.id == "claude" && accepted.tokened != nil)
        // Whose it is isn't known: not the earlier email.
        #expect(accepted.email == nil)
        #expect(accounts.all("claude").count == 1)
        #expect(!accounts.signedOut.contains("claude") && !accounts.lost.contains("claude"))
        let env = accounts.env(accepted, base: ["PATH": "/bin", Shell.claudeToken: "exported"])
        #expect(env[Shell.claudeToken] == made)
        #expect(env["CLAUDE_CONFIG_DIR"] == "/test/new")
        #expect((await PlanAccounts.read(accepted, env: [:])).signedIn)
        // Nothing of the token in what Yab saves.
        #expect(!String(describing: settings.persistentDomain(forName: name) ?? [:]).contains("sk-ant"))
        for value in (settings.persistentDomain(forName: name) ?? [:]).values {
            if let data = value as? Data { #expect(!String(decoding: data, as: UTF8.self).contains("sk-ant")) }
        }
        accounts.dropTokens()
        #expect(accounts.account("claude")?.tokened == nil)
        #expect(AgentKey.secret(ClaudeYearToken.item("claude")) == nil)
    }

    @Test func anotherAccountRunsOnItsOwnToken() throws {
        let extra = PlanAccount(id: "claude.two", cli: "claude", home: "/test/two", tokened: Date())
        let (accounts, settings, name) = try accounts(PlanAccount(id: "claude", cli: "claude"), extras: [extra])
        defer { settings.removePersistentDomain(forName: name); AgentKey.keep(ClaudeYearToken.item(extra.id), key: nil) }
        AgentKey.keep(ClaudeYearToken.item(extra.id), key: made)
        #expect(accounts.env(extra, base: [Shell.claudeToken: "exported"])[Shell.claudeToken] == made)
        #expect(accounts.env(accounts.account("claude"), base: [Shell.claudeToken: "exported"])[Shell.claudeToken] == "exported")
    }

    /// `auth status` says yes from what is saved, so a 401 came back on
    /// every task and Connect said connected without signing in.
    @Test func aSignInTurnedAwayStandsUntilThereIsANewOne() throws {
        let (accounts, settings, name) = try accounts(PlanAccount(id: "claude", cli: "claude", email: "me@example.com"))
        defer { settings.removePersistentDomain(forName: name) }
        #expect(!accounts.stillLost("claude", saved: { _ in nil }))
        accounts.lostSignIn("claude", cli: "claude")
        #expect(accounts.stillLost("claude", saved: { _ in Date().addingTimeInterval(-60) }))
        #expect(PlanAccounts(settings: settings).stillLost("claude", saved: { _ in nil }))
        // Signed in since, in a terminal.
        #expect(!accounts.stillLost("claude", saved: { _ in Date().addingTimeInterval(60) }))
        #expect(!accounts.signedOut.contains("claude"))
    }
}
