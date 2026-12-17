import AppKit
import Foundation
import Testing
import WebKit
@testable import Fast

/// Yab's page overlays (the DevTools highlight, Measure) on a page whose
/// Content-Security-Policy refuses inline styles: still transparent, full
/// screen, borderless, never the browser's default popover box.
struct DevOverlayCSPTests {
    private static let strict = """
    <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'self'">
    <body><p id="loaded">Strict</p></body>
    """

    @MainActor @Test(arguments: [false, true]) func highlightKeepsItsOwnStylesUnderAStrictPolicy(dark: Bool) async throws {
        let web = try await page(Self.strict, dark: dark)
        _ = try await web.evaluateJavaScript(DevHighlight.script + "({\"boxes\":[]}, 1);", in: nil, contentWorld: Self.yab)
        let look = try await self.look(web, "yab-highlight")
        #expect(look["open"] as? Bool == true)
        #expect(look["bg"] as? String == "rgba(0, 0, 0, 0)")
        #expect(look["border"] as? String == "0px")
        #expect(look["full"] as? Bool == true)
    }

    @MainActor @Test func highlightClosesWhenCleared() async throws {
        let web = try await page(Self.strict, dark: false)
        _ = try await web.evaluateJavaScript(DevHighlight.script + "({\"boxes\":[]}, 1);", in: nil, contentWorld: Self.yab)
        _ = try await web.evaluateJavaScript(DevHighlight.script + "(null, 1);", in: nil, contentWorld: Self.yab)
        let look = try await self.look(web, "yab-highlight")
        #expect(look["open"] as? Bool == false)
    }

    @MainActor @Test func measureKeepsItsOwnStylesUnderAStrictPolicy() async throws {
        let web = try await page(Self.strict, dark: false)
        _ = try await web.evaluateJavaScript(Measure.script + "({\"on\":true,\"zoom\":1,\"guides\":[]});", in: nil, contentWorld: Self.yab)
        let look = try await self.look(web, "yab-measure")
        #expect(look["open"] as? Bool == true)
        #expect(look["bg"] as? String == "rgba(0, 0, 0, 0)")
        #expect(look["border"] as? String == "0px")
        #expect(look["full"] as? Bool == true)
        _ = try await web.evaluateJavaScript(Measure.script + "({\"on\":false});", in: nil, contentWorld: Self.yab)
    }

    private static let yab = WKContentWorld.world(name: "yab")

    @MainActor
    private func page(_ html: String, dark: Bool) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        web.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        web.loadHTMLString(html, baseURL: URL(string: "https://page.example.test/"))
        // Until the page itself is in, not the blank document before it.
        let loaded = "document.readyState === 'complete' && !!document.getElementById('loaded')"
        let end = Date().addingTimeInterval(8)
        while Date() < end {
            if (try? await web.evaluateJavaScript(loaded, in: nil, contentWorld: .page) as? Bool) == true { return web }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("the page never loaded")
        return web
    }

    @MainActor
    private func look(_ web: WKWebView, _ tag: String) async throws -> [String: Any] {
        let script = """
        (() => { const h = document.querySelector('\(tag)'); if (!h) return {};
          const s = getComputedStyle(h), r = h.getBoundingClientRect();
          return { open: h.matches(':popover-open'), bg: s.backgroundColor, border: s.borderLeftWidth,
                   full: r.left === 0 && r.top === 0 && r.width === innerWidth && r.height === innerHeight }; })()
        """
        return try await web.evaluateJavaScript(script, in: nil, contentWorld: .page) as? [String: Any] ?? [:]
    }
}
