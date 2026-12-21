import Foundation
import Testing
import WebKit
@testable import Fast

/// WebKit raises an exception, and Yab quits, when a request it has stopped
/// is answered. A page that leaves at once stops its request before the
/// answer's first turn.
@MainActor
struct ChromiumDRMResourceStopTests {
    private final class Request: NSObject, WKURLSchemeTask {
        let request = URLRequest(url: URL(string: "chrome-extension://abcdefghijklmnopabcdefghijklmnop/menu.html")!)
        var answers: [String] = []
        func didReceive(_ response: URLResponse) { answers.append("response") }
        func didReceive(_ data: Data) { answers.append("data") }
        func didFinish() { answers.append("finish") }
        func didFailWithError(_ error: any Error) { answers.append("fail") }
    }

    private func settle(_ done: () -> Bool = { false }) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }

    @available(macOS 15.4, *)
    @Test func aRequestStoppedAtOnceIsNeverAnswered() async {
        let view = WKWebView(frame: .zero)
        let request = Request()
        ChromiumDRMResources.shared.webView(view, start: request)
        ChromiumDRMResources.shared.webView(view, stop: request)
        await settle()
        #expect(request.answers.isEmpty)
    }

    @available(macOS 15.4, *)
    @Test func aRequestNobodyStoppedHearsItsRefusalOnce() async {
        let view = WKWebView(frame: .zero)
        let request = Request()
        ChromiumDRMResources.shared.webView(view, start: request)
        await settle { !request.answers.isEmpty }
        await settle()
        #expect(request.answers == ["fail"])
    }
}
