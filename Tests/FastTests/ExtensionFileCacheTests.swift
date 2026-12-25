import AppKit
import Foundation
import Testing
import WebKit
@testable import Fast

/// When WebKit's memory of an extension's files is cleared before a load, and
/// when it is left alone (ExtensionFileCache). What the worker then runs is
/// evals/extensions/worker_versions.py's to show.
@MainActor
@Suite(.serialized)
struct ExtensionFileCacheTests {
    private final class Count { var clears = 0 }

    private let files = FileManager.default
    private let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-files-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func write(_ text: String, _ path: String, in folder: URL) throws {
        let file = folder.appendingPathComponent(path)
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    /// An extension's folder in place of the one that was there, as an update puts it.
    private func place(_ part: String, manifest: String = #"{"name":"A","version":"1"}"#, at name: String = "one") throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try? files.removeItem(at: folder)
        try write(manifest, "manifest.json", in: folder)
        try write("importScripts('part.js')", "worker.js", in: folder)
        try write(part, "part.js", in: folder)
        return folder
    }

    private func cache(_ count: Count) -> ExtensionFileCache {
        let kept = root.appendingPathComponent("kept", isDirectory: true)
        return ExtensionFileCache(kept: { kept.appendingPathComponent($0 + ".json") }) { count.clears += 1 }
    }

    private func load(_ cache: ExtensionFileCache, _ folder: URL, as id: String = "one") async {
        cache.loaded(id, await cache.ready(id, in: folder), in: folder)
        await cache.read(id)
    }

    @Test func aLaunchAndOffAndOnClearNothing() async throws {
        defer { try? files.removeItem(at: root) }
        let count = Count(), cache = self.cache(count), folder = try place("1")
        await load(cache, folder)
        await load(cache, folder)
        await load(cache, folder)
        #expect(count.clears == 0)
        // The next launch, with files changed while Yab was closed: its
        // page processes are new and keep nothing.
        try write("2", "part.js", in: folder)
        let next = self.cache(count)
        await load(next, folder)
        #expect(count.clears == 0)
    }

    @Test func newFilesClearOnceWhateverPutThemThere() async throws {
        defer { try? files.removeItem(at: root) }
        let count = Count(), cache = self.cache(count)
        await load(cache, try place("1"))
        await load(cache, try place("2"))
        #expect(count.clears == 1)
        // Edited in place, to the same size.
        let folder = root.appendingPathComponent("one")
        try write("3", "part.js", in: folder)
        await load(cache, folder)
        #expect(count.clears == 2)
        await load(cache, folder)
        #expect(count.clears == 2)
    }

    @Test func theSameFilesPutThereAgainClearNothing() async throws {
        defer { try? files.removeItem(at: root) }
        let count = Count(), cache = self.cache(count)
        await load(cache, try place("1", manifest: #"{"name":"A","version":"1"}"#))
        await load(cache, try place("1", manifest: #"{"version":"1","name":"A"}"#))
        #expect(count.clears == 0)
        await load(cache, try place("1", manifest: #"{"version":"2","name":"A"}"#))
        #expect(count.clears == 1)
    }

    @Test func whatYabWritesWhileItRunsIsNoChange() async throws {
        defer { try? files.removeItem(at: root) }
        let count = Count(), cache = self.cache(count), folder = try place("1")
        await load(cache, folder)
        for path in [".yab-shim", "_yab/registered.json", "popup.yab-popup.html", ExtensionRuleMends.redirectFolder + "/ab.js"] {
            try write("new", path, in: folder)
        }
        await load(cache, folder)
        #expect(count.clears == 0)
    }

    @Test func aFailedLoadLeavesTheOldFilesAsTheOnesItRan() async throws {
        defer { try? files.removeItem(at: root) }
        let count = Count(), cache = self.cache(count)
        await load(cache, try place("1"))
        let folder = try place("2")
        _ = await cache.ready("one", in: folder)
        await load(cache, folder)
        #expect(count.clears == 2)
    }

    /// Several updated at once share a clear only if it began after all had
    /// their new files in place: one asking while it runs waits for the next.
    @Test func severalAtOnceShareAClearThatHasNotBegun() async throws {
        defer { try? files.removeItem(at: root) }
        let count = Count()
        var begun: CheckedContinuation<Void, Never>?, finish: CheckedContinuation<Void, Never>?
        let cache = ExtensionFileCache {
            count.clears += 1
            guard count.clears == 1 else { return }
            begun?.resume()
            await withCheckedContinuation { finish = $0 }
        }
        var asked = 0, done = 0
        func ask() -> Task<Void, Never> {
            Task { @MainActor in
                asked += 1
                await cache.clearOnce()
                done += 1
            }
        }
        var asks: [Task<Void, Never>] = []
        await withCheckedContinuation { go in
            begun = go
            asks.append(ask())
        }
        // The first clear runs. Two more ask, then it ends.
        asks += [ask(), ask()]
        while asked < 3 { await Task.yield() }
        #expect(count.clears == 1)
        #expect(done == 0)
        finish?.resume()
        for ask in asks { await ask.value }
        #expect(count.clears == 2)
        #expect(cache.clears == 2)
    }

    /// Through the load every path uses, with the shim Yab puts in.
    @Test func aReinstallClearsOnlyWithOtherFiles() async throws {
        try #require(Store.testing)
        _ = NSApplication.shared
        try files.createDirectory(at: Extensions.folder, withIntermediateDirectories: true)
        let id = "files" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let count = Count(), owner = Extensions(signIn: nil, removeStorageData: { _, _, _ in [] })
        owner.fileCache = cache(count)
        defer {
            owner.remove(id)
            owner.shutDown()
            try? files.removeItem(at: root)
        }
        func install(_ part: String) async throws {
            let staged = try place(part, manifest: #"{"manifest_version":3,"name":"Files","version":"1","permissions":["storage"],"action":{"default_title":"Files"}}"#,
                                   at: "staged")
            try ExtensionShims.prepare(staged, fresh: true)
            let on = try await owner.admit(staged, as: id, fromStore: false, finalFolder: Extensions.folder(for: id), confirm: false, quiet: true,
                                           synced: .init(enabled: true, pinned: false, allowed: ["storage"]))
            try #require(on)
            try #require(owner.contexts[id] != nil)
            await owner.fileCache.read(id)
            owner.setEnabled(id, false)
        }
        try await install("1")
        try await install("1")
        #expect(count.clears == 0)
        try await install("2")
        #expect(count.clears == 1)
    }
}
