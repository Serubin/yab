import AppKit
import Foundation
import Testing
import WebKit
@testable import Fast

/// Pane ends a process only through the extension pool, which refuses one of the tabs' pool: a
/// website's page or service worker is never ended by the recovery of an extension's worker.
@MainActor
@Suite(.serialized)
struct ExtensionPoolEndTests {
    @Test func aWebsitesProcessIsNeverEndedByTheExtensionPool() async throws {
        try #require(Store.testing)
        try #require(WKProcessPool.responds(to: NSSelectorFromString("_webContentProcessInfo")))
        _ = NSApplication.shared
        let configuration = WKWebViewConfiguration()
        configuration.processPool = Web.pool
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), configuration: configuration)
        web.loadHTMLString("<p>a website</p>", baseURL: URL(string: "https://example.com/"))
        var pid: Int32 = 0
        for _ in 0..<100 where pid <= 0 {
            try await Task.sleep(for: .milliseconds(50))
            pid = (web.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
        }
        try #require(pid > 0)
        try #require(Extensions.contentProcesses()?.all.contains { $0.pid == pid } == true)

        #expect(Extensions.endPageProcess(pid) == false)
        try await Task.sleep(for: .seconds(1))
        #expect(Extensions.contentProcesses()?.all.contains { $0.pid == pid } == true, "the website's process was ended")
        #expect(kill(pid, 0) == 0)
    }
}
