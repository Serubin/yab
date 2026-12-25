import Foundation
import Testing
@testable import Fast

/// Shell.talk's CLI after its answer: Claude Code stopped while it renewed
/// its sign-in was signed out, so it ends by itself (Agents.swift).
struct ShellTalkTests {
    /// A CLI that answers, and once its input ends takes a moment to save.
    private func cli(_ after: String) throws -> (folder: URL, binary: String) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("talk-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let binary = folder.appendingPathComponent("cli")
        try ("#!/bin/bash\necho $$ > pid\nread line\necho '{\"answer\":1}'\n" + after + "\n").write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return (folder, binary.path)
    }

    private func soon(_ seconds: Double, _ done: () -> Bool) async -> Bool {
        let until = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < until {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return done()
    }

    @Test func itFinishesWhatItWasSavingAfterItsAnswer() async throws {
        let (folder, binary) = try cli("cat > /dev/null\nsleep 1\necho saved > saved")
        defer { try? FileManager.default.removeItem(at: folder) }
        let began = ContinuousClock.now
        let said = await Shell.talk(binary, [], env: ["PATH": "/usr/bin:/bin"], in: folder, saying: [["ask": 1]]) { $0["answer"] != nil }
        #expect(said?["answer"] as? Int == 1)
        // The answer doesn't wait for it.
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("saved").path))
        #expect(ContinuousClock.now - began < .seconds(6))
        #expect(await soon(15) { FileManager.default.fileExists(atPath: folder.appendingPathComponent("saved").path) })
    }

    @Test func oneThatNeverLeavesIsStopped() async throws {
        let (folder, binary) = try cli("exec sleep 60")
        defer { try? FileManager.default.removeItem(at: folder) }
        let said = await Shell.talk(binary, [], env: ["PATH": "/usr/bin:/bin"], in: folder, saying: [["ask": 1]], leave: 0.3) { $0["answer"] != nil }
        #expect(said != nil)
        let text = try String(contentsOf: folder.appendingPathComponent("pid"), encoding: .utf8)
        let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await soon(15) { kill(pid, 0) != 0 })
    }
}
