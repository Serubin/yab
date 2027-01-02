import Foundation
import JavaScriptCore
import Testing
@testable import Fast

/// The port that keeps a worker at work (extension-shims.js, `yab.keep`).
/// When any port of a worker closes, WebKit forgets all its open ports until
/// the next one opens, and lets the worker go 30 s later though it holds a
/// port to an app: 1Password's left a host running at each start (#1514).
@Suite struct ExtensionKeepTests {
    private func context() throws -> JSContext {
        let script = ExtensionShims.script
        let start = try #require(script.range(of: "  // A worker at work stays, as in Chrome, where every call to an"))
        let end = try #require(script.range(of: "  // Errors in an extension's own pages and worker are told to the browser", range: start.upperBound..<script.endIndex))
        let context = try #require(JSContext())
        context.evaluateScript("""
        var clock = 1000000, ticks = [], log = [], open = 0;
        Date.now = () => clock;
        function setInterval(f) { ticks.push(f); }
        function put(o, k, v) { o[k] = v; }
        // Ten seconds go by.
        function tick() { clock += 10000; ticks.forEach((f) => f()); }
        var kept = new Set(), ownWords = new Set(), worker = true, root = {};
        var chrome = { storage: { local: { get() {}, set() {} } }, runtime: {
          connectNative(name) {
            open++; log.push('open');
            return { postMessage() {}, disconnect() { open--; log.push('close'); } };
          } } };
        var runtime = chrome.runtime;
        """)
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]).replacingOccurrences(of: "__YAB_KEEP__", with: "true"))
        #expect(context.exception == nil)
        return context
    }

    @Test func theLastPortStaysOpenOnceTheWorkerGoesQuiet() throws {
        let c = try context()
        c.evaluateScript("chrome.storage.local.get('a'); for (let i = 0; i < 30; i++) tick();")
        #expect(c.evaluateScript("open")?.toInt32() == 1)
        #expect(c.evaluateScript("log[log.length - 1]")?.toString() == "open")
    }

    @Test func aBusyWorkerOpensAFreshPortInPlaceOfTheLast() throws {
        let c = try context()
        c.evaluateScript("for (let i = 0; i < 30; i++) { if (i % 2 == 0) chrome.storage.local.set({ t: i }); tick(); }")
        #expect(c.evaluateScript("open")?.toInt32() == 1)
        #expect((c.evaluateScript("log.length")?.toInt32() ?? 0) > 40)
    }

    @Test func aWorkerThatCallsNothingOpensNone() throws {
        let c = try context()
        c.evaluateScript("for (let i = 0; i < 30; i++) tick();")
        #expect(c.evaluateScript("log.length")?.toInt32() == 0)
    }
}
