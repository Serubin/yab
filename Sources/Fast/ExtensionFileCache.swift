import CryptoKit
import Foundation

/// The files an extension runs, told apart from those it ran before.
///
/// WebKit's page processes keep what they load from an extension's own
/// address in their memory cache, without an expiry
/// (CachedResource::freshnessLifetime is infinite for any scheme but http).
/// A worker's importScripts, a module's imports and a page's scripts all come
/// through that cache. So an extension taken up again with new files at the
/// same addresses ran its old ones, or a new worker with an old import, which
/// is worse (evals/extensions/worker_versions.py).
enum ExtensionFiles {
    /// What a folder held as it was loaded. `listing` is cheap, a look at
    /// each file's name, number, size and times; `content` is what the files
    /// say, read on the side, nil when they changed before it was read.
    struct Loaded: Sendable {
        let listing: String?
        let content: Task<String?, Never>
    }

    /// Where the last content read is kept, so a launch doesn't read every
    /// extension's files again. Not in the extension's folder: that holds
    /// what WebKit loads and nothing of this.
    static func kept(_ id: String) -> URL {
        Store.file("extension-files").appendingPathComponent(id + ".json")
    }

    private struct Kept: Codable {
        let listing: String
        let content: String
    }

    /// What only Yab writes there, some of it while the extension runs: its
    /// own marks, the user scripts' folder, the popup's copy, the files made
    /// from data: addresses, which are named for what is in them.
    static func yabs(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name.hasPrefix(".yab-") || name.contains(".yab-popup") || name == ".DS_Store"
            || path.hasPrefix("_yab/") || path.hasPrefix(ExtensionRuleMends.redirectFolder + "/")
    }

    private static func paths(in folder: URL) -> [String] {
        var paths: [String] = []
        let walker = FileManager.default.enumerator(atPath: folder.path)
        while let path = walker?.nextObject() as? String { if !yabs(path) { paths.append(path) } }
        return paths.sorted()
    }

    /// Nil when there is no extension there.
    static func listing(of folder: URL) -> String? {
        var hash = SHA256()
        var any = false
        for path in paths(in: folder) {
            var facts = stat()
            guard stat(folder.appendingPathComponent(path).path, &facts) == 0 else { return nil }
            guard facts.st_mode & S_IFMT == S_IFREG else { continue }
            any = true
            hash.update(data: Data("\(path)\0\(facts.st_ino) \(facts.st_size) \(facts.st_mtimespec.tv_sec).\(facts.st_mtimespec.tv_nsec) \(facts.st_ctimespec.tv_sec).\(facts.st_ctimespec.tv_nsec)\n".utf8))
        }
        return any ? hex(hash.finalize()) : nil
    }

    /// What the files say, whichever copy of them this is; nil when one
    /// can't be read.
    static func content(of folder: URL) -> String? {
        let manifest = (try? Data(contentsOf: folder.appendingPathComponent("manifest.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        // Its static rule sets are read by WebKit itself, not by a page:
        // AdBlock's are 170 MB. Their sizes stand for them.
        let rules = Set(((manifest["declarative_net_request"] as? [String: Any])?["rule_resources"] as? [[String: Any]] ?? [])
            .compactMap { ($0["path"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) })
        var hash = SHA256()
        for path in paths(in: folder) {
            let read: Bool = autoreleasepool {
                let url = folder.appendingPathComponent(path)
                var facts = stat()
                guard stat(url.path, &facts) == 0 else { return false }
                guard facts.st_mode & S_IFMT == S_IFREG else { return true }
                hash.update(data: Data("\(path)\0\(facts.st_size)\n".utf8))
                if rules.contains(path) { return true }
                guard var data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
                // Yab writes the manifest anew with its keys in any order.
                if path == "manifest.json", let sorted = try? JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]) { data = sorted }
                hash.update(data: data)
                return true
            }
            guard read else { return nil }
        }
        return hex(hash.finalize())
    }

    /// The content of the files `listing` was made from; nil when they are
    /// others by now.
    static func content(of folder: URL, listing: String?, kept: URL) -> String? {
        guard let listing else { return nil }
        if let data = try? Data(contentsOf: kept), let last = try? JSONDecoder().decode(Kept.self, from: data), last.listing == listing {
            return last.content
        }
        guard let said = content(of: folder), Self.listing(of: folder) == listing else { return nil }
        if let data = try? JSONEncoder().encode(Kept(listing: listing, content: said)) {
            try? FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: kept, options: .atomic)
        }
        return said
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}

/// Lets go of what WebKit's processes keep of an extension's files, when one
/// is about to load with files other than those it last ran in this run of
/// Yab. One for each sign-in's extensions, whose store the cache is.
///
/// Every load comes through here (Extensions.loadOnce), so an update, a
/// Reload, a reinstall, a repair and files edited in place are one case, and
/// a launch, off and on, or a restart with the same files is none.
@MainActor
final class ExtensionFileCache {
    private let clear: @MainActor () async -> Void
    private let kept: @Sendable (String) -> URL
    /// What each last loaded with, kept when it is unloaded or removed: the
    /// processes keep its files then too.
    private var ran: [String: ExtensionFiles.Loaded] = [:]
    private var running: Task<Void, Never>?
    private var waiting: Task<Void, Never>?
    /// For the checks: how often each happened in this run.
    private(set) var clears = 0
    private(set) var loads: [String: Int] = [:]

    init(kept: @escaping @Sendable (String) -> URL = { ExtensionFiles.kept($0) }, clear: @escaping @MainActor () async -> Void) {
        self.kept = kept
        self.clear = clear
    }

    /// Before `id` is loaded from `folder`: its files are in place, and the
    /// ones before are unloaded. Returns when no process has the old ones;
    /// what it returns goes to `loaded` once the load worked.
    func ready(_ id: String, in folder: URL) async -> String? {
        let last = ran[id], kept = self.kept(id)
        let listing = await Task.detached(priority: .userInitiated) { ExtensionFiles.listing(of: folder) }.value
        guard let last, last.listing == nil || last.listing != listing else { return listing }
        // Copied in again, as a Reload does, or unpacked again: other files
        // that may say the same.
        if let before = await last.content.value {
            let now = await Task.detached(priority: .userInitiated) { ExtensionFiles.content(of: folder, listing: listing, kept: kept) }.value
            if now == before { return listing }
        }
        await clearOnce()
        return listing
    }

    func loaded(_ id: String, _ listing: String?, in folder: URL) {
        loads[id, default: 0] += 1
        let kept = self.kept(id)
        ran[id] = .init(listing: listing, content: Task.detached(priority: .utility) {
            ExtensionFiles.content(of: folder, listing: listing, kept: kept)
        })
    }

    /// Once what `id` last loaded has been read. Files replaced before that
    /// count as others, whatever they say: a clear too many, never one too few.
    func read(_ id: String) async { _ = await ran[id]?.content.value }

    /// Several asking at once share one clear, as long as it hasn't begun:
    /// then all their old extensions were unloaded and their new files in
    /// place before it. One that has begun may have passed a process by, so
    /// whoever asks later waits for the next.
    func clearOnce() async {
        if let waiting { return await waiting.value }
        let before = running
        let next = Task { @MainActor in
            await before?.value
            running = waiting
            waiting = nil
            clears += 1
            await clear()
        }
        waiting = next
        await next.value
    }
}
