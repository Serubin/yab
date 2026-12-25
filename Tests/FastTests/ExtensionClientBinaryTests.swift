import AppKit
import Foundation
import Testing
import WebKit
@testable import Fast

/// What a worker posts to its offscreen document goes as a runtime message
/// (extension-shims.js, `sendClients`), and runtime's wire is JSON: a Blob
/// came out as {}. Tampermonkey hands its offscreen document a script's
/// source as a Blob and waits for an object URL of it; the document threw on
/// the {} and never answered, so no script could be saved ("Unable to parse
/// this! :("). A Blob, a File, an ArrayBuffer and a typed array arrive as
/// what they were: from the worker, back over a port passed along with them,
/// and from the document to the worker.
@MainActor
@Suite(.serialized)
struct ExtensionClientBinaryTests {
    private static func until(_ seconds: Double = 30, _ check: () async throws -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try await check() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await check()
    }

    @Test func aBlobPostedToTheOffscreenDocumentArrivesAsABlob() async throws {
        _ = NSApplication.shared
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("yab-client-binary-\(UUID())")
        let owner = Extensions(signIn: UUID())
        let browser = Browser(windowID: UUID())
        owner.browser = browser
        var staged: URL?
        var id: String?
        defer {
            if let id { owner.remove(id) }
            owner.shutDown()
            if let id, ExtensionShims.offscreen[id]?.configuration.webExtensionController === owner.controller {
                ExtensionShims.offscreen[id] = nil
            }
            browser.dozing?.invalidate(); browser.stuck.timer?.invalidate(); browser.pressure?.cancel()
            browser.tabs.forEach { $0.close() }
            if let windowID = browser.windowID {
                try? FileManager.default.removeItem(at: Store.file("session-window-\(windowID.uuidString).json"))
            }
            if owner.signIn != nil { try? FileManager.default.removeItem(at: Extensions.list(of: owner.signIn)) }
            if let staged { try? FileManager.default.removeItem(at: staged) }
            try? FileManager.default.removeItem(at: source)
        }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try #"{"manifest_version":3,"name":"Client binary test","description":"Test","version":"1.0","permissions":["offscreen"],"background":{"service_worker":"sw.js"}}"#
            .write(to: source.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        // Tampermonkey's worker, in short: the offscreen document found among
        // the worker's clients, a Blob posted to it with a port for the
        // answer. The answer, a Blob too, is told back in plain words.
        try """
            (async () => {
              const url = chrome.runtime.getURL('offscreen.html');
              await chrome.offscreen.createDocument({ url: 'offscreen.html', reasons: ['BLOBS'], justification: 'test' });
              const page = (await clients.matchAll({ includeUncontrolled: true })).find((client) => client.url === url);
              if (!page) return;
              // What the document posts to its worker, told back in plain words.
              self.addEventListener('message', async (event) => {
                const up = event.data && event.data.up;
                if (up !== undefined) page.postMessage({ toldUp: { blob: up instanceof Blob, text: up instanceof Blob ? await up.text() : null } });
              });
              const channel = new MessageChannel();
              channel.port1.onmessage = async (event) => {
                const back = event.data && event.data.back;
                page.postMessage({ told: { blob: back instanceof Blob, text: back instanceof Blob ? await back.text() : null } });
              };
              page.postMessage({
                blob: new Blob(['hello blob'], { type: 'text/x-test' }),
                file: new File(['a file'], 'name.txt', { type: 'text/plain', lastModified: 1234 }),
                buffer: new Uint8Array([1, 2, 3]).buffer,
                view: new Uint16Array([4, 5]),
                part: new Uint8Array(new Uint8Array([9, 8, 7, 6]).buffer, 1, 2),
                deep: { list: ['plain', new Blob(['deep'])] },
                plain: 'kept',
              }, [channel.port2]);
              // Posted after the Blob, heard after it.
              page.postMessage({ after: true });
              // A Blob that is the whole message.
              page.postMessage(new Blob(['whole']));
            })();
            """.write(to: source.appendingPathComponent("sw.js"), atomically: true, encoding: .utf8)
        try """
            globalThis.order = [];
            navigator.serviceWorker.addEventListener('message', async (event) => {
              const data = event.data || {};
              if (data instanceof Blob) { globalThis.whole = { text: await data.text() }; return; }
              if (data.after) { order.push('after'); return; }
              if (data.told) { globalThis.told = data.told; return; }
              if (data.toldUp) { globalThis.toldUp = data.toldUp; return; }
              // Anything else that isn't the first message: a Blob that came as {}.
              if (data.plain === undefined) return;
              order.push('first');
              const text = async (value) => value instanceof Blob ? await value.text() : null;
              globalThis.got = {
                blob: data.blob instanceof Blob, blobType: data.blob instanceof Blob ? data.blob.type : null, blobText: await text(data.blob),
                file: data.file instanceof File, fileName: data.file instanceof File ? data.file.name : null,
                fileModified: data.file instanceof File ? data.file.lastModified : null, fileText: await text(data.file),
                buffer: data.buffer instanceof ArrayBuffer ? Array.from(new Uint8Array(data.buffer)) : null,
                view: data.view instanceof Uint16Array ? Array.from(data.view) : null,
                part: data.part instanceof Uint8Array ? Array.from(data.part) : null,
                deep: await text(data.deep && data.deep.list && data.deep.list[1]),
                deepPlain: data.deep && data.deep.list ? data.deep.list[0] : null,
                plain: data.plain, ports: event.ports.length,
              };
              if (event.ports[0]) event.ports[0].postMessage({ back: new Blob(['and back']) });
              const registration = await navigator.serviceWorker.ready;
              registration.active.postMessage({ up: new Blob(['and up']) });
            });
            """.write(to: source.appendingPathComponent("offscreen.js"), atomically: true, encoding: .utf8)
        try "<html><body><script src=offscreen.js></script></body></html>"
            .write(to: source.appendingPathComponent("offscreen.html"), atomically: true, encoding: .utf8)
        let prepared = try await owner.prepare(folder: source)
        staged = prepared.staged
        id = prepared.id
        let candidate = Extensions.Candidate(id: prepared.id, fromStore: prepared.fromStore,
                                            staged: prepared.staged, source: prepared.source,
                                            name: prepared.name, version: prepared.version, about: prepared.about,
                                            icon: prepared.icon, wants: prepared.wants, extras: prepared.extras,
                                            shortcuts: prepared.shortcuts)
        try #require(await owner.add(candidate))
        let context = try #require(owner.contexts[candidate.id])
        try? await context.loadBackgroundContent()

        func read(_ name: String) async -> [String: Any]? {
            guard let page = ExtensionShims.offscreen[candidate.id],
                  let text = try? await page.evaluateJavaScript("JSON.stringify(globalThis.\(name) || null)") as? String,
                  let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
            return value
        }
        #expect(try await Self.until { await read("got") != nil }, "The offscreen document never heard the worker")
        let got = await read("got") ?? [:]
        #expect(got["blob"] as? Bool == true, "\(got)")
        #expect(got["blobType"] as? String == "text/x-test")
        #expect(got["blobText"] as? String == "hello blob")
        #expect(got["file"] as? Bool == true)
        #expect(got["fileName"] as? String == "name.txt")
        #expect(got["fileModified"] as? Int == 1234)
        #expect(got["fileText"] as? String == "a file")
        #expect(got["buffer"] as? [Int] == [1, 2, 3])
        #expect(got["view"] as? [Int] == [4, 5])
        #expect(got["part"] as? [Int] == [8, 7])
        #expect(got["deep"] as? String == "deep")
        #expect(got["deepPlain"] as? String == "plain")
        #expect(got["plain"] as? String == "kept")
        #expect(got["ports"] as? Int == 1)
        // The other way, over the port that came with it.
        #expect(try await Self.until { await read("told") != nil }, "The worker never heard the answer")
        let told = await read("told") ?? [:]
        #expect(told["blob"] as? Bool == true, "\(told)")
        #expect(told["text"] as? String == "and back")
        // And what the document posts to its worker.
        #expect(try await Self.until { await read("toldUp") != nil }, "The worker never heard the document")
        let toldUp = await read("toldUp") ?? [:]
        #expect(toldUp["blob"] as? Bool == true, "\(toldUp)")
        #expect(toldUp["text"] as? String == "and up")
        #expect(try await Self.until { await read("whole") != nil }, "A Blob alone never arrived")
        #expect((await read("whole") ?? [:])["text"] as? String == "whole")
        let page = try #require(ExtensionShims.offscreen[candidate.id])
        let order = try await page.evaluateJavaScript("globalThis.order.join(',')") as? String
        #expect(order == "first,after")
    }
}
